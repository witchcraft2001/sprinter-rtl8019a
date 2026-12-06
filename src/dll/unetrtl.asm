; ======================================================
; UNETRTL.DLL - RTL8019AS network backend for the UNET
; universal network API.  libman 1.3 / L1 relocatable library.
;
; Implements the frozen UNET contract in src/include/unet.inc on
; top of this kit's own driver and stack (rtl8019 / arp / dns /
; resolve / tcp / udp / icmp).  Function numbers, register ABI
; and NERR_* codes are identical to UNETESP.DLL, so one consumer
; binary drives either card: pick the DLL by name at run time.
;
; Build (see tools/build.sh):
;   sprinter-mkdll build src/dll/unetrtl.asm --format l1 --target 1.3 \
;     --assembler sjasmplus -I src/include -I src/lib \
;     --name "UNETRTL v0.2.20" --version 0.2 --no-compress \
;     -o build/UNETRTL.DLL
;
; The L1 header has a compact, encoded major.minor version plus a
; 15-byte human-readable name field.  tools/build.sh writes the full
; PACKAGE_VERSION into that field as `UNETRTL v<version>` so consumers
; can identify the exact DLL revision without decoding the header.
;
; --- Layout notes (read before editing) ---------------------------
;
; * Exactly ONE `ORG` may appear in this file, and it must be the
;   first one: sprinter-mkdll rewrites only the first ORG line it
;   finds, to 0x20 and 0x120 for the two relocation passes (the
;   32-byte L1 header precedes the code image).
; * The two passes must produce byte-identical LENGTHS; mkdll diffs
;   them to build the relocation bitmap.  Never make a DS or a
;   conditional depend on anything pass-sensitive.
; * Sizes must be literals, never a difference of two addresses -
;   in a relocatable image both operands get relocated.
; * The first bytes of the code image are the 24-entry JP table.
;   Dispatch is image_base + 0x20 + 3*function.
;
; --- Why the BSS lives INSIDE the image ---------------------------
;
; AGENTS.md forbids zero-filled buffers inside an .EXE, because
; `--raw` emits them to disk for nothing.  For a DLL the trade-off
; inverts and the rule is deliberately reversed here:
;
;   - libman relocates us into window 1 (0x4000) or window 2
;     (0x8000).  The kit's absolute BSS map (0xA000..0xAFFF) is
;     INSIDE window 2 - a DLL loaded there would write its own
;     state over its own code.
;   - libman packs several DLLs into one 16 KB page, so memory past
;     our declared image length may belong to another library.
;   - DSS paged memory is not an escape either: paged blocks map
;     through WIN0..WIN3, and WIN3 is the ISA window whenever the
;     driver is active.
;
; So all state is `DS n,0` inside the image, and memmap.inc is
; pointed at it via LIBBSS_CUSTOM.  A useful side effect: every
; l_load re-zeroes the whole thing from the file, so l_free +
; l_load is a guaranteed clean reset with no stale state.
;
; --- ISA window discipline ----------------------------------------
;
; @ISA.ISA_OPEN samples the caller's IFF2, then DIs and maps the
; card at 0xC000..0xFFFF; @ISA.ISA_CLOSE restores MMU3 and restores
; that sampled IFF2 (EI only if it was set).  ISA.IS_OPEN is a flag,
; not a nesting counter, so library-internal close/reopen pairs nest
; correctly inside our bracket.  EVERY UNET function returns with
; the window CLOSED and the caller's IFF restored to what it was on
; entry - a consumer that keeps interrupts enabled (e.g. for a music
; player) never has them force-enabled or force-disabled by us.
; Functions that only read the environment (GETCAPS, STATUS,
; GETINFO, LASTERR, SETOPT, RXPAUSE, RXRESUME) never open it at all -
; DSS lives in page 3, which the ISA window occupies.
;
; Window 3 is refused at load time for the same reason UNETESP
; refuses it: we would page ourselves out during every call.
; ======================================================

	DEFINE	UNET_DLL
	DEFINE	LIB_NO_CONSOLE		; no DSS_PCHARS / DSS_EXIT from libraries
	DEFINE	UTIL_NO_DELAY_MS	; DLL uses only the 1 ms and 2 ms primitives

; Library slices this DLL needs.  Deliberately NOT: USE_CMDL (the argv
; machinery and DIE_USAGE's print-and-exit), USE_FILE, USE_UTIL_EXIT*,
; USE_DHCP, USE_NETCFG_LOAD, and the resolver/PING libraries
; (resolve_lib, dns_lib, icmp_lib): their DLL counterpart is the WIN0
; cold overlay (src/dll/unetrtl_cold.asm) driven by RUN_JOB below.
	DEFINE	USE_RTL_INIT_NORMAL
	DEFINE	USE_RTL_SEND_FRAME
	DEFINE	USE_RTL_WAIT_PTX
	DEFINE	USE_RTL_RING_HAS_PACKET
	DEFINE	USE_RTL_READ_PACKET
	DEFINE	USE_RTL_PEEK_PACKET	; leave another channel's head frame queued
	DEFINE	USE_ARP_BUILD_REQUEST
	DEFINE	USE_ARP_ANSWER
	DEFINE	USE_NETENV
	DEFINE	USE_TCP
	DEFINE	USE_TCP_RELIABLE_SEND	; bounded per-MSS ACK wait + retransmit
	DEFINE	USE_TCP_ASYNCSEND	; UNET_OPT_SENDSLICE / NERR_AGAIN
	DEFINE	USE_TCP_CONTEXT_FULL	; all live receive state follows its channel
	DEFINE	USE_TCP_MULTICHAN
	DEFINE	USE_TCP_LISTEN		; UNET_CAP_LISTEN passive open
	DEFINE	USE_UDP
	DEFINE	USE_UDP_MULTICHAN
	DEFINE	USE_UTIL_FORMAT
	DEFINE	USE_UTIL_PARSE_DEC_BYTE
	DEFINE	USE_UTIL_PARSE_HEX_BYTE

	INCLUDE "dss.inc"
	INCLUDE "sprinter.inc"
	INCLUDE "isa.inc"
	INCLUDE "rtl8019.inc"
	INCLUDE "unet.inc"
	INCLUDE "coldctx.inc"

; Capability mask.  RXFLOW is CLEAR: the card buffers receive in its
; ~6.4 KB byte-mode ring, so RXPAUSE/RXRESUME are genuine no-ops here (unlike
; the ESP backend, where the consumer must honour them).
; TRANSPARENT is a v1 gap.  RAWETH stays clear even though the card
; can do it: slots 0..17 have no raw-frame entry point, and
; advertising a capability with nothing to call would be a lie.
; ASYNCSEND is SET: TCP SEND can suspend with NERR_AGAIN instead of
; blocking for up to SEND_ATTEMPTS*SEND_ACK_TIMEOUT_MS; see
; UNET_OPT_SENDSLICE and F_SEND's resume path below.  LISTEN is SET:
; passive TCP open via F_LISTEN/F_UNLISTEN and F_RECV's .listen path.
UNETRTL_CAPS	EQU UNET_CAP_TCP | UNET_CAP_UDP | UNET_CAP_RESOLVE | UNET_CAP_PING | UNET_CAP_MULTICHAN | UNET_CAP_ASYNCSEND | UNET_CAP_LISTEN

UNET_CHANNELS	EQU 2
MAX_HOST_LEN	EQU 128			; matches UNETESP; also bounds the
MAX_PORT_LEN	EQU 15			; resolver's own scratch usage
; Measured worst case: "RTL hw=0/#0300 st=NETINIT nerr=09 tcp=00
; res=00 tx=04/02/03/22" + NUL is 63 bytes (NETINIT/CONNECT/UDPOPEN/
; RESOLVE tie for the longest stage mnemonic at 7 chars; see ST_*
; below). 64 holds every complete diagnostic including its NUL. The
; trailing " regs=..." CR/ISR/DCR/RCR/TCR/IMR/PSTART/PSTOP/BNRY/CURR
; dump this string used to carry was dropped for LISTEN's image
; budget (see CAPTURE_DIAG/BUILD_LASTERR); every EXE utility still
; prints that dump directly via its own @RTL.SNAPSHOT_REGS call.
LASTERR_SIZE	EQU 64

	ORG 0x0000			; the ONLY ORG; mkdll rewrites it
DLL_IMAGE_ORIGIN	EQU $

; ======================================================
; libman export table.  Entry N is at image_base + 0x20 + 3*N.
; ======================================================
	MODULE UNET

	JP	INIT			; 0  load hook
	JP	FINI			; 1  free hook
	JP	F_GETCAPS		; 2
	JP	F_NETINIT		; 3
	JP	F_NETDONE		; 4
	JP	F_CONNECT		; 5
	JP	F_SEND			; 6
	JP	F_RECV			; 7
	JP	F_CLOSE			; 8
	JP	F_STATUS		; 9
	JP	F_UDPOPEN		; 10
	JP	F_RESOLVE		; 11
	JP	F_PING			; 12
	JP	F_RXPAUSE		; 13
	JP	F_RXRESUME		; 14
	JP	F_GETINFO		; 15
	JP	F_LASTERR		; 16
	JP	F_SETOPT		; 17
	JP	F_LISTEN		; 18
	JP	F_UNLISTEN		; 19
	JP	F_NOTSUP		; 20 reserved
	JP	F_NOTSUP		; 21 reserved
	JP	F_NOTSUP		; 22 reserved
	JP	F_NOTSUP		; 23 reserved

	ENDMODULE

; ======================================================
; In-image BSS.  Placed immediately after the jump table so every
; symbol derived from it is a BACKWARD reference by the time
; memmap.inc and the libraries are assembled - no forward-referenced
;	EQU	chains for mkdll's two-pass byte diff to trip over.
;
; Offsets and sizes are literals for mkdll's relocation model.
; Environment values borrow RX_BUF only outside live frame processing.
; LIBBSS therefore holds util/driver scratch (104 bytes), not a private
; 256-byte environment buffer. TCP data survives in the two 536-byte queues.
; Zero-copy TX needs 60 bytes for persistent TCP/UDP/ARP headers.
; The resolver/PING job stages its host name there and the cold overlay
; builds DNS/PING frames over it (plus adjacent RX storage) before polling
; frames; INIT scratch borrows it too.  DNS rebuilds every retry from the
; cold page's own copy of the name and XID; a received frame never
; supplies retransmit storage.
; RX remains 1514 bytes for a maximum UDP datagram. No additional page is allocated
; for SEND/persist. CH_TCP holds both swap slices: 38 + 34 = 72 bytes;
; the advertised local receive window stays global outside those slices.
BSS_LIB	EQU 0x0000	; 104 bytes
BSS_JOB	EQU 0x0068	; 27 bytes
BSS_TCP	EQU 0x0083	; 76 bytes
BSS_UDP	EQU 0x00CF	; 24 bytes
BSS_OUR_IP	EQU 0x00E7	; 4 bytes
BSS_OUR_MAC	EQU 0x00EB	; 6 bytes
BSS_CANCELLED	EQU 0x00F1	; 1 bytes
BSS_LASTERR_FROZEN	EQU 0x00F2	; 1 bytes
BSS_LASTERR	EQU 0x00F3	; 64 bytes
BSS_TX_BUF	EQU 0x0133	; 60 bytes
BSS_RX_HDR	EQU 0x016F	; 4 bytes
BSS_RX_BUF	EQU 0x0173	; 1514 bytes
BSS_CH_TCP	EQU 0x075D	; 72 bytes
BSS_CH_UDP	EQU 0x07A5	; 24 bytes
BSS_PEND_LEN	EQU 0x07BD	; 4 bytes
BSS_PEND_OFF	EQU 0x07C1	; 4 bytes
BSS_CLOSED	EQU 0x07C5	; 2 bytes
BSS_LOST	EQU 0x07C7	; 2 bytes
BSS_PEND_BUF	EQU 0x07C9	; 1072 bytes
DLL_BSS_SIZE EQU 0x0BF9
	; The cold overlay derives RX_HDR/RX_BUF from TX_BUF and OUR_MAC from
	; OUR_IP (src/include/coldctx.inc).
	ASSERT BSS_TX_BUF + 60 == BSS_RX_HDR
	ASSERT BSS_RX_HDR + 4 == BSS_RX_BUF
	ASSERT BSS_OUR_IP + 4 == BSS_OUR_MAC
	; PEND_CLEAR_A walks between these fields with fixed INC HL steps.
	ASSERT BSS_PEND_OFF == BSS_PEND_LEN + 4
	ASSERT BSS_LOST == BSS_CLOSED + 2

DLL_BSS
	DS	DLL_BSS_SIZE, 0

	DEFINE	LIBBSS_CUSTOM
LIBBSS_BASE		EQU DLL_BSS + BSS_LIB
CMDL_BSS_BASE		EQU DLL_BSS + BSS_LIB	; unused: the USE_CMDL_PARSE
						; slice is pure code, no BSS
RESOLVE_BSS_BASE	EQU DLL_BSS + BSS_JOB	; unused: no resolve_lib/icmp_lib
TCP_BSS_BASE		EQU DLL_BSS + BSS_TCP
UDP_BSS_BASE		EQU DLL_BSS + BSS_UDP
ICMP_BSS_BASE		EQU DLL_BSS + BSS_JOB

	INCLUDE "memmap.inc"
	; DNS query maximum: Ethernet/IP/UDP (42), DNS header (12), an
	; encoded <=128-byte name (at most input+2), and QTYPE/QCLASS (4).
	; It, the fixed 32-byte PING and the staged name all stay inside
	; TX_BUF/RX_HDR and the head of RX_BUF.
DLL_DNS_FRAME_MAX	EQU 42 + 12 + MAX_HOST_LEN + 2 + 4
	ASSERT	DLL_DNS_FRAME_MAX <= 60 + 4 + 128
	ASSERT 14 + 20 + 8 + 32 <= 60 + 4 + 128 ; PING builds before live RX
	ASSERT	JB_SIZE == 27			; BSS_JOB below
	; CH_TCP_CTX must hold SELECT_CHANNEL's full two-slice swap or the
	; second SWAP_BYTES call overruns into CH_UDP_CTX -- which the same
	; call is swapping too, so both get corrupted on every channel
	; switch.  Equality, not >=: a slot LARGER than the swap would mean
	; TCP BSS was added to without deciding whether the new state is
	; per-channel (extend TCP_SWAP_TAIL_SIZE) or global (leave it out,
	; like TCP_ADV_WIN_HI/LO) -- both mistakes have now happened once.
	ASSERT	BSS_CH_UDP - BSS_CH_TCP == TCP_CTX_SIZE + TCP_SWAP_TAIL_SIZE

; ======================================================
; The @MAIN contract the stack libraries compile against
; (see src/lib/resolve_lib.asm:48-57 and src/lib/tcp_lib.asm:31-36).
; In an EXE these come from the app; here the DLL supplies them.
; ======================================================
	MODULE MAIN

OUR_IP		EQU DLL_BSS + BSS_OUR_IP	; 4, from NET_IP
OUR_MAC		EQU DLL_BSS + BSS_OUR_MAC	; 6, from NET_MAC
CANCELLED	EQU DLL_BSS + BSS_CANCELLED	; 1
TX_BUF		EQU DLL_BSS + BSS_TX_BUF
RX_HDR		EQU DLL_BSS + BSS_RX_HDR
RX_BUF		EQU DLL_BSS + BSS_RX_BUF
RX_BUF_SIZE	EQU 1514		; 14+20+8+1472 (standard UDP MTU)

CH_TCP_CTX	EQU DLL_BSS + BSS_CH_TCP	; inactive channel swap slot
CH_UDP_CTX	EQU DLL_BSS + BSS_CH_UDP	; inactive channel swap slot
CH_PEND_LEN	EQU DLL_BSS + BSS_PEND_LEN
CH_PEND_OFF	EQU DLL_BSS + BSS_PEND_OFF
CH_CLOSED	EQU DLL_BSS + BSS_CLOSED ; 0 live, 1 peer FIN, 2 terminal SEND failure
CH_LOST		EQU DLL_BSS + BSS_LOST
CH_PEND_BUF	EQU DLL_BSS + BSS_PEND_BUF
CH_PEND_SIZE	EQU 536

; ------------------------------------------------------
; TICK_AND_CHECK_KEY: ~1 ms pace + optional cancel poll, called
; from every wait loop in tcp_lib / resolve_lib / udp_lib / icmp_lib.
;
; The ISA window MUST be closed across the delay so the 50 Hz system
; interrupt is serviced (it runs from the page the window covers),
; and DSS_SCANKEY may remap page 3 outright.  Since ISA_CLOSE now
; restores the caller's own IFF2 instead of forcing EI, a consumer
; that called into UNET with interrupts already disabled runs this
; delay -- and the DSS_SCANKEY poll below -- with IRQs off too: the
; delay is a plain CPU busy loop so it still paces correctly, but
; CANCELKEYS is inert for such a caller because the 50 Hz ISR never
; fills the keyboard buffer without interrupts. This is expected: we
; only ever restore what the caller had, never grant more than that.
;
; Unlike an EXE, a library never grabs the keyboard uninvited: the
; key poll happens only after the consumer asked for it with
; SETOPT CANCELKEYS.  Esc, Ctrl+C and Ctrl+Z are all accepted so a
; portable consumer behaves the same on the ESP and RTL backends.
;   Out: CF=0 continue; CF=1 cancelled (CANCELLED set).
;   Trashes A, BC, DE.
; ------------------------------------------------------
TICK_AND_CHECK_KEY
	CALL	@ISA.ISA_CLOSE			; window closed + EI, THEN delay
	CALL	@UTIL.DELAY_1MS
	LD	A,(UNET.CANCEL_MODE)
	OR	A
	JR	Z,.NO_KEY
	LD	C,DSS_SCANKEY
	RST	DSS
	JR	Z,.NO_KEY
	LD	A,E
	CP	0x1B				; Esc
	JR	Z,.CANCEL
	CP	0x07				; Ctrl+G (ESP backend's key)
	JR	Z,.CANCEL
	CP	0x03				; Ctrl+C (this kit's key)
	JR	Z,.CANCEL
	CP	0x1A				; Ctrl+Z
	JR	NZ,.NO_KEY
	LD	A,B
	AND	KB_CTRL | KB_L_CTRL | KB_R_CTRL
	JR	Z,.NO_KEY
.CANCEL
	LD	A,1
	LD	(CANCELLED),A
	CALL	@ISA.ISA_OPEN
	SCF
	RET
.NO_KEY
	CALL	@ISA.ISA_OPEN
	OR	A				; CF=0
	RET

	ENDMODULE

; ======================================================
; UNET function bodies
; ======================================================
	MODULE UNET

; ------------------------------------------------------
; Function 0 - INIT (libman load hook).
; libman propagates THIS function's carry as the load error, so it
; is the one place where CF is meaningful.  Learn our own window by
; popping the return address of a local CALL, and refuse window 3.
; ------------------------------------------------------
INIT
	CALL	.here
.here
	POP	HL				; HL = our real runtime address
	LD	A,H
	AND	0xC0
	LD	(WIN_BASE),A
	CP	0xC0
	JR	Z,.refuse
	XOR	A				; CF=0, A=0: loaded
	RET
.refuse
	LD	A,NERR_HW
	SCF
	RET

; ------------------------------------------------------
; Function 1 - FINI (libman free hook).
; ------------------------------------------------------
FINI
	CALL	CANCEL_PENDING
	; Unarm any active listener before tearing down both channels --
	; otherwise RELEASE_OR_REARM would re-arm an accepted connection's
	; listener right as the DLL is being unloaded.
	LD	A,0xFF
	LD	(LISTEN_CH),A
	CALL	CLOSE_LINK
	XOR	A
	RET

; ------------------------------------------------------
; Function 2 - GETCAPS.  Callable before NETINIT.
; ------------------------------------------------------
F_GETCAPS
	LD	DE,UNETRTL_CAPS
	LD	IX,UNET_ABI_VERSION
	XOR	A
	RET

; ------------------------------------------------------
; Function 3 - NETINIT.  Bring the card up.
; NERR_BUSY protects a suspended SEND; there is no remote firmware
; that can still be warming up.
; ------------------------------------------------------
F_NETINIT
	CALL	CHECK_ASYNC_PEND
	JP	C,RET_BUSY
	; Unarm any active listener before tearing down both channels --
	; the card is about to be reset, invalidating every peer tuple.
	LD	A,0xFF
	LD	(LISTEN_CH),A
	XOR	A
	LD	(@MAIN.CANCELLED),A
	LD	A,ST_NETINIT
	LD	(STAGE),A
	CALL	CLOSE_LINK			; a repeated NETINIT is safe
	CALL	RESET_CHANNEL_STATE
	; Parse NET_IP / NET_MAC directly into the live slots, then validate the
	; optional backend marker.  This keeps each environment value to one read
	; through NETENV's shared buffer.
	LD	HL,ENVN_IP
	LD	DE,@MAIN.OUR_IP
	CALL	@NETENV.GET_IP
	JP	C,RET_NONET
	LD	HL,ENVN_MAC
	LD	DE,@MAIN.OUR_MAC
	CALL	@NETENV.GET_MAC
	JP	C,RET_NONET
	CALL	ENV_BACKEND_OK
	JP	C,RET_NONET
	LD	HL,@MAIN.OUR_MAC
	LD	(@ARP.OUR_MAC_PTR),HL
	LD	HL,@MAIN.OUR_IP
	LD	(@ARP.OUR_IP_PTR),HL
	; Card.  UNETRTL.DLL compiles INIT_BASE as env-only (image budget
	; -- see rtl8019.asm's IFDEF UNET_DLL in INIT_BASE): it honours
	; NET_RTL_HW and does not auto-scan.  It leaves the window OPEN on
	; success, CLOSED on failure.  Failure means the env is missing,
	; malformed, or the chip did not answer at the pinned slot/base --
	; all three are fixed the same way (run IFUP/NETCFG once), so this
	; maps to NERR_NONET rather than NERR_HW.
	; The resolver and PING live in a WIN0 overlay (image budget -- see
	; src/lib/win0cold.asm); best-effort, one-time.  Its own idempotency
	; check makes a repeated NETINIT safe.  A failure here does not fail
	; NETINIT: LISTEN and already-open channels keep working in full.
	; F_RESOLVE/F_PING gate on WIN0COLD.READY and report NERR_NOTSUP;
	; CONNECT/UDPOPEN resolve their host argument (literal IPs included)
	; through the same overlay, so they fail too -- WIN0COLD.RUN returns
	; CF=1, which RUN_JOB reports as an ARP failure (NERR_CONNECT).
	CALL	@WIN0COLD.INIT
	LD	A,1				; default slot ISA1, as the apps do
	LD	(@ISA.ISA_SLOT),A
	CALL	@RTL.INIT_BASE
	JP	C,RET_NONET
	CALL	@RTL.RESET
	JR	C,.hw_fail
	LD	HL,@MAIN.OUR_MAC
	LD	A,RCR_AB
	CALL	@RTL.INIT_NORMAL
	CALL	CAPTURE_AND_CLOSE		; snapshot, then close the window
	LD	A,1
	LD	(INITED),A
	JP	RET_OK
.hw_fail
	CALL	CAPTURE_AND_CLOSE
	JP	RET_HW

; ------------------------------------------------------
; Function 8 - CLOSE / Function 4 - NETDONE (shared tail).
; ------------------------------------------------------
F_CLOSE
	CALL	CHECK_CHANNEL
	JP	C,RET_PARAM
	LD	A,(APEND_CH)
	CP	0xFF
	JR	Z,.close
	LD	HL,ARG_CH
	CP	(HL)
	JP	NZ,RET_BUSY
	CALL	CANCEL_PENDING
.close
	CALL	CLOSE_CHANNEL
	JP	RET_A
F_NETDONE
	CALL	CANCEL_PENDING
	; Unarm any active listener before tearing down both channels --
	; otherwise RELEASE_OR_REARM would re-arm an accepted connection's
	; listener right as the network is being taken down.
	LD	A,0xFF
	LD	(LISTEN_CH),A
	CALL	CLOSE_LINK
	JP	RET_A

; ------------------------------------------------------
; Function 5 - CONNECT (TCP).
; ------------------------------------------------------
F_CONNECT
	CALL	CHECK_ASYNC_PEND
	JP	C,RET_BUSY
	CALL	CHECK_CHANNEL
	JP	C,RET_PARAM
	LD	(ARG_DE),DE
	LD	(ARG_IX),IX
	LD	A,ST_CONNECT
	LD	(STAGE),A
	LD	A,(INITED)
	AND	A
	JP	Z,RET_STATE
	CALL	GET_CH_STATE
	AND	A
	JP	NZ,RET_STATE			; already open
	CALL	CHECK_HOST_PORT
	JP	C,RET_PARAM
	LD	HL,(ARG_IX)
	CALL	PARSE_U16			; port string -> HL
	JP	C,RET_PARAM
	LD	A,H
	OR	L
	JP	Z,RET_PARAM			; port 0 is not connectable
	LD	(ARG_PORT),HL
	XOR	A
	LD	(@MAIN.CANCELLED),A
	CALL	RESOLVE_AND_ARP			; ISA open .. close inside
	JP	C,MAP_RESOLVE_FAIL
	LD	A,(ARG_CH)
	CALL	SELECT_CHANNEL
	LD	A,(ARG_CH)
	CALL	PEND_CLEAR_A
	; Fill the tcp_lib session tuple.
	LD	HL,JOB_IP
	LD	DE,TCP_REMOTE_IP
	LD	BC,4
	LDIR
	LD	HL,JOB_MAC
	LD	DE,TCP_REMOTE_MAC
	LD	BC,6
	LDIR
	LD	HL,(ARG_PORT)
	LD	A,H
	LD	(TCP_REMOTE_PORT_HI),A
	LD	A,L
	LD	(TCP_REMOTE_PORT_LO),A
	XOR	A
	LD	(TCP_STATE),A			; force CLOSED before OPEN
	LD	(TCP_ABORTED),A
	CALL	@ISA.ISA_OPEN
	CALL	@TCP.OPEN
	JR	C,.fail
	CALL	CAPTURE_AND_CLOSE
	LD	A,1
	CALL	SET_CH_STATE			; 1 = TCP
	JP	RET_OK
.fail
	CALL	CAPTURE_AND_CLOSE
	JP	MAP_TCP_FAIL

; ------------------------------------------------------
; Function 6 - SEND.
; A TCP call hands the whole buffer to TCP.SEND, which segments it at
; the peer's MSS and keeps several segments in flight; the ABI hides
; that exactly as UNETESP hides its 2048-byte CIPSEND cap.  A UDP
; channel sends one datagram per call.
;   Out: DE = bytes actually sent, valid on the error paths too.
; ------------------------------------------------------
F_SEND
	CALL	CHECK_CHANNEL
	JP	C,RET_PARAM
	LD	(ARG_DE),DE
	LD	(ARG_IX),IX
	LD	A,ST_SEND
	LD	(STAGE),A
	CALL	GET_CH_STATE
	AND	A
	JP	Z,RET_STATE
	LD	A,(ARG_CH)
	CALL	SELECT_CHANNEL
	CALL	GET_CH_STATE
	CP	3
	JP	Z,RET_STATE			; listening, not yet accepted: nothing to send to
	CP	2
	JP	Z,.udp
	; -- TCP --
	LD	A,(APEND_CH)
	CP	0xFF
	JR	Z,.fresh_send
	; A SEND is suspended.  Only the SAME channel, buffer and length
	; may continue it (unet.inc / docs/UNETAPI.md): a different call
	; would lose the pending byte-count result, and a fresh SEND on
	; the pend channel would duplicate stream bytes already sent.
	LD	HL,APEND_CH
	LD	A,(ARG_CH)
	CP	(HL)
	JP	NZ,RET_STATE
	LD	HL,(APEND_BUF)
	LD	DE,(ARG_DE)
	OR	A
	SBC	HL,DE
	JP	NZ,RET_STATE
	LD	HL,(APEND_LEN)
	LD	DE,(ARG_IX)
	OR	A
	SBC	HL,DE
	JP	NZ,RET_STATE
	; Valid resume: the buffer already passed CHECK_BUF_RANGE on the
	; original call.  TCP.SEND_RESUME re-enters the step that suspended.
	LD	A,0xFF
	LD	(APEND_CH),A		; consumed; a fresh AGAIN re-arms it
	CALL	@ISA.ISA_OPEN
	LD	HL,(ARG_DE)
	LD	BC,(ARG_IX)
	CALL	@TCP.SEND_RESUME
	JR	.after_send
.fresh_send
	LD	A,(TCP_ABORTED)
	OR	A
	JP	NZ,SEND_CLOSED
	LD	HL,(ARG_DE)
	LD	BC,(ARG_IX)
	CALL	CHECK_BUF_RANGE
	JP	C,RET_PARAM
	LD	DE,0
	LD	HL,(ARG_IX)
	LD	A,H
	OR	L
	JP	Z,RET_OK			; nothing to send
	CALL	@TCP.SEND.SLICE	; one budget for the complete public call
	CALL	@ISA.ISA_OPEN
	LD	HL,(ARG_DE)
	LD	BC,(ARG_IX)
	CALL	@TCP.SEND
.after_send
	JR	C,.fail
	CALL	@ISA.ISA_CLOSE
	LD	DE,(ARG_IX)
	JP	RET_OK
.fail
	LD	A,(TCP_LAST_FAIL)
	CP	@TCP.F_AGAIN
	JR	Z,.suspend
	CP	@TCP.F_RST
	JR	Z,.peer_end
	; Includes an accepted FIN leaving a non-covering ACK: keep its queued
	; response, but never let a fresh SEND overwrite the range still in flight.
	LD	A,1
	LD	(TCP_ABORTED),A
	LD	A,(ARG_CH)
	CALL	CLOSED_ADDR_A
	LD	(HL),2
.peer_end
	CALL	SEND_PROGRESS
	PUSH	DE
	CALL	CAPTURE_AND_CLOSE
	CALL	MAP_TCP_SEND_FAIL		; A = NERR_*, CF=0
	POP	DE
	RET
.suspend
	; Independent work quantum exhausted; the overall
	; SEND_ATTEMPTS budget is not exhausted.  Not an error: close the
	; window WITHOUT a diagnostic capture and park the resume-contract
	; state for F_SEND's resume branch above.
	CALL	@ISA.ISA_CLOSE
	LD	A,(ARG_CH)
	LD	(APEND_CH),A
	LD	HL,(ARG_DE)
	LD	(APEND_BUF),HL
	LD	HL,(ARG_IX)
	LD	(APEND_LEN),HL
	CALL	SEND_PROGRESS
	LD	A,NERR_AGAIN
	JP	RET_A
.udp
	; One MTU-bounded datagram; only its header uses TX scratch.
	LD	HL,UDPLIB_MAX_PAYLOAD
	LD	DE,(ARG_IX)
	OR	A
	SBC	HL,DE
	JP	C,RET_PARAM
	LD	HL,(ARG_DE)
	LD	BC,(ARG_IX)
	CALL	CHECK_BUF_RANGE
	JP	C,RET_PARAM
	CALL	@ISA.ISA_OPEN
	LD	HL,(ARG_DE)
	LD	BC,(ARG_IX)
	CALL	@UDP.SEND
	JR	C,.udp_fail
	CALL	@ISA.ISA_CLOSE
	LD	DE,(ARG_IX)
	JP	RET_OK
.udp_fail
	CALL	CAPTURE_AND_CLOSE
	LD	DE,0
	LD	A,NERR_SEND
	JP	RET_A

SEND_CLOSED
	LD	DE,0
	LD	A,NERR_CLOSED
	JP	RET_A

; DE = acknowledged bytes of the call, partial segments included.
SEND_PROGRESS
	CALL	@TCP.SEND.PROGRESS
	EX	DE,HL
	RET

; ------------------------------------------------------
; Function 7 - RECV.
;
; Selected-channel TCP payload goes straight from RX_BUF to the caller and
; only a final non-fitting tail uses its 536-byte queue.  Foreign TCP payload
; is still queued while the other channel waits; UDP can remain protected at
; the NIC ring head until its owner is read.
; ------------------------------------------------------
F_RECV
	CALL	RECV_IMPL
	PUSH	AF
	LD	A,0xFF
	LD	(RX_DIRECT_CH),A
	POP	AF
	RET
RECV_IMPL
	CALL	CHECK_CHANNEL
	JP	C,RET_PARAM
	LD	(ARG_DE),DE
	LD	(ARG_IX),IX
	LD	(ARG_IY),IY
	LD	A,ST_RECV
	LD	(STAGE),A
	CALL	GET_CH_STATE
	AND	A
	JP	Z,RET_STATE
	LD	HL,(ARG_DE)
	LD	BC,(ARG_IX)
	CALL	CHECK_BUF_RANGE
	JP	C,RET_PARAM
	LD	A,(APEND_CH)
	CP	0xFF
	JR	Z,.not_suspended
	LD	HL,ARG_CH
	CP	(HL)
	JR	Z,.pending_only
	CALL	GET_CH_STATE
	CP	2
	JR	Z,.not_suspended		; drain the other channel's UDP head
.pending_only
	; TCP ACKs belong to the suspended SEND and its byte-count result.
	; Other TCP receives remain memory-only until that SEND resumes.
	LD	HL,0
	LD	(COPY_LEN),HL
	CALL	COPY_PENDING_ARG
	CALL	BUILD_RECV_FLAGS
	LD	DE,(COPY_LEN)
	JP	RET_OK
.not_suspended
	LD	A,(ARG_CH)
	CALL	SELECT_CHANNEL
	CALL	GET_CH_STATE
	CP	3
	JP	Z,.listen
	CP	2
	JP	Z,.udp
	; -- TCP --
	LD	A,(TCP_ABORTED)
	OR	A
	JR	Z,.live_tcp
	LD	HL,0
	LD	(COPY_LEN),HL
	CALL	COPY_PENDING_ARG
	LD	DE,(COPY_LEN)
	LD	A,D
	OR	E
	LD	A,NERR_CLOSED
	JP	Z,.zero_return
	CALL	BUILD_RECV_FLAGS
	LD	DE,(COPY_LEN)
	JP	RET_OK
.live_tcp
	; A failed cumulative ACK from the preceding drain is retried before
	; touching the pending data or the NIC.  The debt is per-channel because
	; RECV_UNACKED is part of the swapped TCP context.
	CALL	FLUSH_RECV_ACK
	JP	C,.hw
	; FLUSH_RECV_ACK returns A=0 on either successful path.
	LD	H,A
	LD	L,A
	LD	(COPY_LEN),HL
	; Serve the existing remainder first, directly into the caller buffer.
	CALL	COPY_PENDING_ARG
	LD	HL,(ARG_IX)
	LD	A,H
	OR	L
	JP	Z,.return_drain
	; A FIN seen last time with trailing data already delivered.
	LD	A,(ARG_CH)
	CALL	CLOSED_ADDR_A
	LD	A,(HL)
	OR	A
	JR	Z,.no_closed_pending
	; A saved FIN belongs after every byte already queued for this channel.
	; If this call copied the last pending tail, return those bytes now and
	; report CLOSED only on the following call.
	LD	HL,(COPY_LEN)
	LD	A,H
	OR	L
	JP	NZ,.return_drain
	JP	.report_closed
.no_closed_pending
	LD	A,(ARG_CH)
	LD	(RX_DIRECT_CH),A
	; FLUSH_RECV_ACK closes the preceding call's transient caller-buffer
	; window.  Publish this call's newly available capacity before waiting,
	; otherwise a window-aware peer remains throttled to the durable 536-byte
	; pending queue for the lifetime of the connection.  Only when it is
	; wider than what the peer last heard: after an idle call the same ACK
	; again would be a pure duplicate, which BSD stacks answer with a
	; retransmission.
	CALL	RX_WINDOW
	LD	DE,(TCP_ADV_LAST)
	OR	A
	SBC	HL,DE
	JR	C,.window_known
	JR	Z,.window_known
	CALL	@ISA.ISA_OPEN
	CALL	@TCP.SEND_DUP_ACK
	JP	C,.open_window_fail
	CALL	@ISA.ISA_CLOSE
.window_known
	LD	A,0xFF
	LD	(FOREIGN_HINT),A
	XOR	A
	LD	(@MAIN.CANCELLED),A
	; Pending data already satisfied the blocking part of this call.  Allow
	; two ticks for the peer to answer the window update, then keep filling
	; with one-tick polls; never wait the caller's full timeout after returning
	; saved bytes.  Otherwise the first TCP.RECV may use IY.  IY=0 means poll
	; in the public ABI but tcp_lib reads zero as its 30 s default, so clamp
	; that path to 1.
	LD	HL,(COPY_LEN)
	LD	A,H
	OR	L
	LD	HL,2
	JR	NZ,.have_to
	LD	HL,(ARG_IY)
	LD	A,H
	OR	L
	JR	NZ,.have_to
	LD	HL,1
.have_to
	LD	(@TCP.RECV_TIMEOUT),HL
	; Bit 7 is a scoped internal flag.  The low seven bits remain the
	; ordinary receive-ACK debt counter and are flushed on every exit.
	LD	HL,@TCP.RECV_UNACKED
	SET	7,(HL)
.drain_loop
	CALL	@ISA.ISA_OPEN
	CALL	@TCP.RECV			; -> HL=data, BC=len
	JR	C,.rx_err_open
	CALL	@ISA.ISA_CLOSE
	; All calls after the first use a short two-tick coalescing wait.  This
	; lets the next RTL8019AS frame arrive after the preceding one without
	; turning a partly filled public buffer into another long blocking read.
	; A caller's original IY is consumed only by the first TCP.RECV.
	LD	HL,2
	LD	(@TCP.RECV_TIMEOUT),HL
	; A segment carrying FIN is the end of the stream even when its data
	; fitted exactly.  STORE_TCP_PAYLOAD has already delivered the bytes.
	LD	A,(TCP_STATE)
	CP	@TCP.ST_CLOSE_WAIT
	JR	Z,.mark_fin
	LD	HL,(ARG_IX)
	LD	A,H
	OR	L
	JP	Z,.return_drain
	; Keep draining short polls until the caller buffer is full or no
	; frame is immediately available.  STORE_TCP_PAYLOAD splits a crossing
	; segment: the fitting prefix goes to the caller and the acknowledged
	; tail goes to the durable pending queue before this loop can return.
	JP	.drain_loop
.mark_fin
	LD	A,(ARG_CH)
	CALL	CLOSED_ADDR_A
	LD	(HL),1
	JP	.return_drain
.rx_err_open
	LD	A,(TCP_STATE)
	CP	@TCP.ST_CLOSE_WAIT
	JR	Z,.peer_fin_open
	; Unexpected receive failures retain a chip snapshot for LASTERR.
	CALL	CAPTURE_AND_CLOSE
	LD	A,(TCP_LAST_FAIL)
	CP	@TCP.F_SEND
	JP	Z,.return_drain
	; Timeout is not an error at this layer: idle, link still alive.
	CP	@TCP.F_TIMEOUT
	JP	Z,.return_drain
	CP	@TCP.F_OTHER
	JP	Z,.return_drain
	CP	@TCP.F_CANCEL
	JR	Z,.cancelled
	CP	@TCP.F_RST
	JR	Z,.reset_by_peer
	CALL	FLUSH_RECV_ACK
	JR	C,.hw
	LD	A,NERR_PROTO
	; Common no-data error return below also normalises the ABI outputs.
.zero_return
	LD	DE,0
	LD	IX,0
	JP	RET_A
.reset_by_peer
	CALL	RELEASE_WITH_PENDING
	LD	DE,(COPY_LEN)		; bytes already copied remain visible with CLOSED
	CALL	BUILD_RECV_FLAGS
	LD	A,NERR_CLOSED
	JP	RET_A
.cancelled
	XOR	A
	LD	(@MAIN.CANCELLED),A
	CALL	FLUSH_RECV_ACK
	JR	C,.hw
	LD	A,NERR_CANCEL
	JR	.zero_return
.peer_fin_open
	CALL	@ISA.ISA_CLOSE
.peer_fin
	; FIN, possibly carrying a last data segment.
	LD	A,(ARG_CH)
	CALL	CLOSED_ADDR_A
	LD	(HL),1
	LD	BC,(TCP_RX_DATA_LEN)
	LD	A,B
	OR	C
	JR	NZ,.peer_fin_data
	; Pending bytes copied at entry remain observable even when the peer's
	; separate FIN follows immediately.  Report CLOSED on the next call.
	LD	HL,(COPY_LEN)
	LD	A,H
	OR	L
	JR	NZ,.return_drain
.report_closed
	CALL	FLUSH_RECV_ACK
	JR	C,.hw
	LD	A,(ARG_CH)
	CALL	CLOSED_ADDR_A
	LD	(HL),0
	CALL	RELEASE_OR_REARM
	LD	DE,0
	CALL	BUILD_RECV_FLAGS
	LD	A,NERR_CLOSED
	JP	RET_A
.peer_fin_data
	JR	.return_drain
.hw
	LD	A,NERR_HW
	JR	.zero_return
.open_window_fail
	; COPY_PENDING_ARG has already taken the queued bytes out of the
	; queue: return them even though the window update failed.  The
	; DIRTY mark stays, so the next RECV retries that update.
	CALL	CAPTURE_AND_CLOSE
	JR	.drain_ack_failed

.return_drain
	CALL	FLUSH_RECV_ACK
	JR	C,.drain_ack_failed
.return_drain_ok
	CALL	BUILD_RECV_FLAGS
	LD	DE,(COPY_LEN)
	JP	RET_OK
.drain_ack_failed
	LD	DE,(COPY_LEN)
	LD	A,D
	OR	E
	JR	NZ,.return_drain_ok
	JR	.hw
.listen
	; -- Passive open: progress the accept, one bounded poll --
	XOR	A
	LD	(@MAIN.CANCELLED),A
	LD	HL,(ARG_IY)
	LD	A,H
	OR	L
	JR	NZ,.listen_have_to
	LD	HL,1
.listen_have_to
	LD	(TCP_TIMEOUT_LEFT),HL
	CALL	@ISA.ISA_OPEN
	CALL	@TCP.LISTEN_POLL
	JR	C,.listen_fail
	CALL	@ISA.ISA_CLOSE
	OR	A
	JR	Z,.listen_idle
	; Accepted: promote to a normal open TCP channel and re-enter the
	; established-connection path above, non-blocking, so an
	; uncommitted data-/FIN-bearing final ACK is delivered in this
	; same call; a pure-ACK accept simply finds nothing new yet.
	LD	A,1
	CALL	SET_CH_STATE
	LD	A,1
	LD	(LISTEN_ACCEPTED),A
	LD	HL,1
	LD	(ARG_IY),HL
	JP	.not_suspended
.listen_idle
	LD	DE,0
	CALL	BUILD_RECV_FLAGS
	JP	RET_OK
.listen_fail
	LD	A,(TCP_LAST_FAIL)
	CP	@TCP.F_CANCEL
	JR	Z,.listen_cancel
	CP	@TCP.F_OTHER
	JR	Z,.listen_other
	; F_SEND: the SYN+ACK reply could not be transmitted.
	CALL	CAPTURE_AND_CLOSE
	JP	RET_HW
.listen_cancel
	XOR	A
	LD	(@MAIN.CANCELLED),A
	CALL	@ISA.ISA_CLOSE
	LD	DE,0
	LD	A,NERR_CANCEL
	JP	RET_A
.listen_other
	CALL	@ISA.ISA_CLOSE
	JR	.listen_idle
.udp
	; -- UDP: one datagram per call --
	LD	A,0xFF
	LD	(FOREIGN_HINT),A
	XOR	A
	LD	(@MAIN.CANCELLED),A
	CALL	@ISA.ISA_OPEN
	LD	HL,(ARG_DE)
	LD	BC,(ARG_IX)
	LD	DE,(ARG_IY)
	; UNET defines IY=0 as a non-blocking poll.  udp_lib uses a
	; decrementing 16-bit budget, where zero would underflow to
	; 0xFFFF and wait about 65 seconds.  Match the TCP adapter:
	; inspect the ring once, then expire on its first 1 ms tick.
	LD	A,D
	OR	E
	JR	NZ,.udp_have_to
	INC	DE
.udp_have_to
	CALL	@UDP.RECV
	JR	C,.udp_err
	CALL	@ISA.ISA_CLOSE
	CALL	BUILD_RECV_FLAGS
	LD	A,(UDPLIB_RX_FLAGS)
	AND	1
	JR	Z,.udp_ok
	PUSH	IX
	POP	HL
	SET	0,L				; bit0: datagram was truncated
	PUSH	HL
	POP	IX
.udp_ok
	LD	DE,(UDPLIB_RX_LEN)
	JP	RET_OK
.udp_err
	CALL	CAPTURE_AND_CLOSE
	LD	IX,0
	LD	DE,0
	LD	A,(UDPLIB_LAST_FAIL)
	CP	@UDP.F_CANCEL
	JR	Z,.udp_cancel
	CP	@UDP.F_TIMEOUT
	JR	Z,.udp_idle
	CP	@UDP.F_OTHER
	JR	NZ,.udp_proto
.udp_idle
	CALL	BUILD_RECV_FLAGS
	XOR	A				; timeout/XCHAN = idle, per the ABI
	RET
.udp_proto
	LD	A,NERR_PROTO
	JP	RET_A
.udp_cancel
	JP	RET_CANCEL

; ------------------------------------------------------
; Scoped receive ACK support.
;
; Bit 7 of TCP.RECV_UNACKED is an internal DLL-only defer flag.  The
; low seven bits count accepted segments whose cumulative ACK has not
; left yet.  FLUSH_RECV_ACK clears the scope and emits exactly one ACK
; when the count is non-zero.  A failed send leaves the low bits intact,
; so the next public RECV can retry it.
; ------------------------------------------------------
FLUSH_RECV_ACK
	LD	A,(TCP_STATE)
	OR	A
	RET	Z				; peer reset: never advertise another receive window
	LD	A,0xFF
	LD	(RX_DIRECT_CH),A
	LD	A,(ACTIVE_CH)
	CALL	DIRTY_ADDR_A
	LD	A,(HL)
	LD	(HL),0
	OR	A
	JR	Z,.debt
	LD	HL,@TCP.RECV_UNACKED
	SET	0,(HL)
.debt
	LD	HL,@TCP.RECV_UNACKED
	RES	7,(HL)
	LD	A,(HL)
	OR	A
	RET	Z
	CALL	@ISA.ISA_OPEN
	CALL	@TCP.SEND_DUP_ACK
	JR	C,.flush_fail
	CALL	@ISA.ISA_CLOSE
	XOR	A
	LD	(@TCP.RECV_UNACKED),A
	RET
.flush_fail
	CALL	@ISA.ISA_CLOSE
	SCF
	RET

; Add BC bytes to the moving caller destination/remaining capacity and
; the total returned by this F_RECV call.
ADVANCE_COPY_BC
	LD	HL,(ARG_DE)
	ADD	HL,BC
	LD	(ARG_DE),HL
	LD	HL,(ARG_IX)
	OR	A
	SBC	HL,BC
	LD	(ARG_IX),HL
	LD	HL,(COPY_LEN)
	ADD	HL,BC
	LD	(COPY_LEN),HL
	RET

; Copy BC bytes from HL to the moving caller destination and account them.
COPY_ARG_BC
	PUSH	BC
	LD	DE,(ARG_DE)
	LDIR
	LD	(QUEUE_SRC),HL
	POP	BC
	JP	ADVANCE_COPY_BC

; Copy as much of the selected channel's pending queue as fits.  The
; helper updates the moving destination, remaining capacity, total and
; the pending offset/length; no NIC access is involved.
COPY_PENDING_ARG
	LD	A,(ARG_CH)
	CALL	PEND_LEN_ADDR_A
	LD	(QUEUE_LEN),HL
	LD	C,(HL)
	INC	HL
	LD	B,(HL)
	LD	A,B
	OR	C
	RET	Z
	LD	H,B
	LD	L,C
	LD	DE,(ARG_IX)
	SBC	HL,DE
	JR	C,.take
	LD	BC,(ARG_IX)
.take
	LD	A,B
	OR	C
	RET	Z
	LD	A,(ARG_CH)
	CALL	DIRTY_ADDR_A
	LD	(HL),1
	LD	A,(ARG_CH)
	CALL	PEND_BUF_ADDR_A
	EX	DE,HL
	LD	A,(ARG_CH)
	CALL	PEND_OFF_ADDR_A
	PUSH	BC
	LD	C,(HL)
	INC	HL
	LD	B,(HL)
	LD	H,B
	LD	L,C
	ADD	HL,DE
	POP	BC
	CALL	COPY_ARG_BC
	; Subtract the copied amount from the pending length.
	LD	HL,(QUEUE_LEN)
	LD	E,(HL)
	INC	HL
	LD	D,(HL)
	EX	DE,HL
	LD	E,C
	LD	D,B
	SBC	HL,DE
	PUSH	HL
	LD	HL,(QUEUE_LEN)
	POP	DE
	LD	(HL),E
	INC	HL
	LD	(HL),D
	LD	A,D
	OR	E
	JR	Z,.clear_off
	; Pending remains: advance its offset by the copied amount.
	LD	A,(ARG_CH)
	CALL	PEND_OFF_ADDR_A
	LD	E,(HL)
	INC	HL
	LD	D,(HL)
	EX	DE,HL
	LD	E,C
	LD	D,B
	ADD	HL,DE
	EX	DE,HL
	LD	A,(ARG_CH)
	CALL	PEND_OFF_ADDR_A
	LD	(HL),E
	INC	HL
	LD	(HL),D
	RET
.clear_off
	LD	A,(ARG_CH)
	CALL	PEND_OFF_ADDR_A
	XOR	A
	LD	(HL),A
	INC	HL
	LD	(HL),A
	RET

; Build IX flags for ARG_CH.  Loss is sticky until reported; the optional
; XCHAN bit is driven by queued data/close on the other channel.
; Out: IX = RECV flag word.  Preserves DE -- four call sites set the
; returned byte count in DE BEFORE calling this (see .report_closed,
; .idle, .reset_by_peer), so a clobber here silently
; corrupts RECV's return value.  PEND_HAS_A below is the one helper
; that used to break that; keep it DE-clean.
BUILD_RECV_FLAGS
	LD	C,0
	LD	A,(ARG_CH)
	CALL	PEND_LEN_ADDR_A
	LD	A,(HL)
	INC	HL
	OR	(HL)
	JR	Z,.no_more
	SET	1,C
.no_more
	LD	A,(ARG_CH)
	CALL	LOST_ADDR_A
	LD	A,(HL)
	OR	A
	JR	Z,.no_lost
	LD	(HL),0
	SET	2,C
.no_lost
	LD	A,(ARG_CH)
	XOR	1
	PUSH	BC
	CALL	PEND_HAS_A
	POP	BC
	JR	Z,.no_xchan
	SET	3,C
.no_xchan
	LD	B,0
	PUSH	BC
	POP	IX
	RET

; ------------------------------------------------------
; Function 9 - STATUS.
; A=0xFF reports the network state WITHOUT touching the card, so a
; launcher can poll it cheaply.
; ------------------------------------------------------
F_STATUS
	CP	0xFF
	JR	Z,.netstat
	CALL	CHECK_CHANNEL
	JP	C,RET_PARAM
	CALL	GET_CH_STATE
	CP	3
	JR	Z,.listening
	AND	A
	LD	DE,0
	JR	Z,.check_pending
	LD	DE,UNET_ST_CONN
	; This channel is the current listener's accepted peer: also
	; report UNET_ST_ACCEPT.
	LD	A,(LISTEN_CH)
	LD	HL,ARG_CH
	CP	(HL)
	JR	NZ,.check_pending
	LD	A,(LISTEN_ACCEPTED)
	OR	A
	JR	Z,.check_pending
	LD	A,E
	OR	UNET_ST_ACCEPT
	LD	E,A
	JR	.check_pending
.listening
	LD	DE,UNET_ST_LISTEN
.check_pending
	LD	A,(ARG_CH)
	CALL	CLOSED_ADDR_A
	LD	A,(HL)
	CP	2
	JR	NZ,.connection_live
	RES	1,E
.connection_live
	LD	A,(ARG_CH)
	CALL	PEND_HAS_A
	JR	Z,.status_done
	LD	A,E
	OR	UNET_ST_RXPEND
	LD	E,A
.status_done
	XOR	A
	RET
.netstat
	CALL	ENV_IS_UP
	JR	C,.notup
	LD	DE,1				; bit0: configured
	LD	A,(INITED)
	AND	A
	JR	Z,.cfg
	LD	DE,3				; bit0 | bit1: NETINIT done
.cfg
	XOR	A
	RET
.notup
	LD	DE,0
	LD	A,NERR_NONET
	JP	RET_A

; ------------------------------------------------------
; Function 10 - UDPOPEN.
; ------------------------------------------------------
F_UDPOPEN
	CALL	CHECK_ASYNC_PEND
	JP	C,RET_BUSY
	CALL	CHECK_CHANNEL
	JP	C,RET_PARAM
	LD	(ARG_DE),DE
	LD	(ARG_IX),IX
	LD	(ARG_IY),IY
	LD	A,ST_UDPOPEN
	LD	(STAGE),A
	LD	A,(INITED)
	AND	A
	JP	Z,RET_STATE
	CALL	GET_CH_STATE
	AND	A
	JP	NZ,RET_STATE
	CALL	CHECK_HOST_PORT
	JP	C,RET_PARAM
	LD	HL,(ARG_IX)
	CALL	PARSE_U16			; remote port
	JP	C,RET_PARAM
	LD	A,H
	OR	L
	JP	Z,RET_PARAM
	LD	(ARG_PORT),HL
	; Optional local port string; 0 selects udp_lib's default.
	LD	HL,0
	LD	(ARG_LPORT),HL
	LD	HL,(ARG_IY)
	LD	A,H
	OR	L
	JR	Z,.no_lport
	LD	DE,MAX_PORT_LEN
	CALL	CHECK_STRARG
	JP	C,RET_PARAM
	LD	HL,(ARG_IY)
	CALL	PARSE_U16
	JP	C,RET_PARAM
	LD	(ARG_LPORT),HL
.no_lport
	LD	HL,(ARG_LPORT)
	LD	A,H
	OR	L
	JR	NZ,.have_lport
	LD	HL,@UDP.DEF_LOCAL_PORT
	LD	A,(ARG_CH)
	ADD	A,L
	LD	L,A			; defaults: channel 0=C400, channel 1=C401
	LD	(ARG_LPORT),HL
.have_lport
	XOR	A
	LD	(@MAIN.CANCELLED),A
	CALL	RESOLVE_AND_ARP
	JP	C,MAP_RESOLVE_FAIL
	LD	A,(ARG_CH)
	CALL	SELECT_CHANNEL
	LD	A,(ARG_CH)
	CALL	PEND_CLEAR_A
	LD	HL,JOB_IP
	LD	DE,JOB_MAC
	LD	BC,(ARG_PORT)
	LD	IY,(ARG_LPORT)
	CALL	@UDP.OPEN
	LD	A,2
	CALL	SET_CH_STATE			; 2 = UDP
	JP	RET_OK

; ------------------------------------------------------
; Function 11 - RESOLVE.
; CAP_RESOLVE is set AND works on this backend: software DNS in the
; WIN0 cold overlay, driven by RUN_JOB.  NERR_NOTSUP happens only when
; NETINIT could not load the overlay from the DLL's own file (see
; F_NETINIT's WIN0COLD.INIT call) -- the honest report for a resolver
; whose code is not in memory.
; ------------------------------------------------------
F_RESOLVE
	LD	(ARG_IX),IX
	LD	A,ST_RESOLVE
	CALL	JOB_ENTRY
	LD	HL,(ARG_IX)
	LD	BC,16
	CALL	CHECK_BUF_RANGE
	JP	C,RET_PARAM
	LD	A,JOB_RESOLVE
	CALL	RUN_JOB_CLOSE
	JP	C,MAP_RESOLVE_FAIL
	LD	HL,JOB_IP
	LD	DE,(ARG_IX)
	CALL	@UTIL.FORMAT_IPV4
	JP	RET_OK

; ------------------------------------------------------
; Function 12 - PING.
; DE returns an approximate round-trip time: this stack has no
; millisecond clock, so it is the poll-loop tick count consumed.
; A reply on the first drain pass reports 0.
; ------------------------------------------------------
F_PING
	LD	(JOB_BLOCK + JB_PING),IY
	LD	A,ST_PING
	CALL	JOB_ENTRY
	LD	HL,(JOB_BLOCK + JB_PING)
	LD	A,H
	OR	L
	JR	NZ,.have_to
	LD	HL,1000				; sane default if the caller passed 0
	LD	(JOB_BLOCK + JB_PING),HL
.have_to
	LD	A,JOB_PING
	CALL	RUN_JOB
	CALL	CAPTURE_AND_CLOSE		; preserves AF
	LD	DE,(JOB_BLOCK + JB_PING)	; RTT
	JP	NC,RET_OK
	LD	DE,0
	JP	MAP_RESOLVE_FAIL

; ------------------------------------------------------
; JOB_ENTRY: the common prologue of RESOLVE and PING.
;   In:  A = ST_*, DE = host string.
;   Returns to its caller only when the call may proceed; otherwise it
;   drops that return address and ends the public call itself.
; ------------------------------------------------------
JOB_ENTRY
	LD	(ARG_DE),DE
	LD	E,A
	POP	BC				; return address into F_RESOLVE / F_PING
	CALL	CHECK_ASYNC_PEND		; preserves A, DE
	JP	C,RET_BUSY
	; The resolver and the echo live in the WIN0 cold overlay; without
	; it, honestly report NOTSUP.
	LD	A,(@WIN0COLD.READY)
	OR	A
	JP	Z,RET_NOTSUP
	LD	A,E
	LD	(STAGE),A
	LD	A,(INITED)
	AND	A
	JP	Z,RET_STATE			; the resolver needs the NIC
	LD	HL,(ARG_DE)
	LD	DE,MAX_HOST_LEN
	CALL	CHECK_STRARG
	JP	C,RET_PARAM
	XOR	A
	LD	(@MAIN.CANCELLED),A
	PUSH	BC
	RET

; ------------------------------------------------------
; Functions 13 / 14 - RXPAUSE / RXRESUME.
;
; Genuine no-ops: the card buffers receive in its own ~6.4 KB byte-mode ring
; and there is no flow-control state a consumer could get wrong.
; They return NERR_OK even before NETINIT - UNETESP returns
; NERR_STATE there because its UART base is not yet known, but
; mirroring that would make a portable consumer that pauses early
; fail on exactly one backend.  CAP_RXFLOW is clear, so a consumer
; that checks capabilities skips these entirely.
; ------------------------------------------------------
F_RXPAUSE
F_RXRESUME
	XOR	A
	RET

; ------------------------------------------------------
; Function 15 - GETINFO.
; Field 0 is the backend tag; 1..12 map onto the NET_* variables
; published by NETCFG / IFUP.  SSID (8) and BAUD (9) are Wi-Fi-only
; and return an empty string, as the ABI expects for a backend that
; has no such property.
; ------------------------------------------------------
F_GETINFO
	LD	(ARG_A),A
	LD	(ARG_DE),DE
	LD	(ARG_IX),IX
	LD	HL,(ARG_IX)
	LD	A,H
	OR	L
	JP	Z,RET_PARAM			; max=0 has no room for the NUL
	LD	HL,(ARG_DE)
	LD	BC,(ARG_IX)
	CALL	CHECK_BUF_RANGE
	JP	C,RET_PARAM
	LD	A,(ARG_A)
	AND	A
	JR	Z,.backend
	CP	INFO_FIELD_COUNT
	JR	NC,.empty
	; index the env-name table with (field - 1)
	LD	L,A
	LD	H,0
	DEC	HL
	ADD	HL,HL
	LD	DE,INFO_NAME_TABLE
	ADD	HL,DE
	LD	E,(HL)
	INC	HL
	LD	D,(HL)
	LD	A,D
	OR	E
	JR	Z,.empty			; SSID / BAUD: no RTL equivalent
	EX	DE,HL				; HL = env var name
	CALL	@NETENV.GET_RAW			; HL -> value in NETENV_VAL_BUF
	JR	NC,.copyout
	LD	HL,LIT_EMPTY
	JR	.copyout
.backend
	LD	HL,LIT_RTL
	JR	.copyout
.empty
	LD	HL,LIT_EMPTY
.copyout
	LD	DE,(ARG_DE)
	LD	BC,(ARG_IX)
	CALL	COPY_LIMITED
	XOR	A
	RET

; ------------------------------------------------------
; Function 16 - LASTERR.
;
; There is no AT-command transcript to echo on this backend, so we
; return the RTL equivalent: the chip and stack state captured at
; the moment of failure.  CAPTURE_DIAG snapshots it with the ISA
; window still open; this function is a pure formatter and touches
; no hardware, so it can never report a chip that has since moved on.
;
; Layout (head-truncated, unlike UNETESP which keeps the tail: this
; string is fixed-format, so the high-value fields come first and a
; short caller buffer still sees hw / st / nerr / tcp / res):
;   RTL hw=1/#0300 st=CONNECT nerr=04 tcp=02 res=00 tx=E4/42/01/22
; No raw NIC-register dump here (image budget); a DLL-based consumer
; that needs CR/ISR/DCR/RCR/TCR/IMR/PSTART/PSTOP/BNRY/CURR reads them
; the same way every EXE utility does, via its own diagnostic path.
; ------------------------------------------------------
F_LASTERR
	LD	(ARG_DE),DE
	LD	(ARG_IX),IX
	LD	HL,(ARG_IX)
	LD	A,H
	OR	L
	JP	Z,RET_PARAM
	LD	HL,(ARG_DE)
	LD	BC,(ARG_IX)
	CALL	CHECK_BUF_RANGE
	JP	C,RET_PARAM
	; Once a call has failed, the buffer holds that call's frozen line
	; (RET_A) and is returned as is.  Until then every LASTERR builds a
	; fresh line from live state, so a consumer polling it on a healthy
	; DLL sees the current stage rather than an empty string or the line
	; of its own first poll.
	LD	A,(LASTERR_FROZEN)
	OR	A
	CALL	Z,BUILD_LASTERR
	LD	HL,LASTERR_BUF
	LD	DE,(ARG_DE)
	LD	BC,(ARG_IX)
	CALL	COPY_LIMITED
	XOR	A
	RET

; ------------------------------------------------------
; Function 17 - SETOPT.
; RXTRIG is a valid option id in the shared ABI that this backend
; simply has no hardware for, which is what NERR_NOTSUP means -
; NERR_PARAM would wrongly suggest the consumer passed garbage.
; ------------------------------------------------------
F_SETOPT
	CP	UNET_OPT_CANCELKEYS
	JR	Z,.cancelkeys
	CP	UNET_OPT_RXTRIG
	JP	Z,RET_NOTSUP
	CP	UNET_OPT_SENDSLICE
	JR	Z,.sendslice
	JP	RET_PARAM
.cancelkeys
	LD	A,D
	OR	E
	JR	Z,.store_cancel
	LD	A,1
.store_cancel
	LD	(CANCEL_MODE),A
	XOR	A
	RET
.sendslice
	LD	A,D
	OR	E
	JR	Z,.store_slice			; 0 = blocking, the default: no clamp
	LD	A,D
	OR	A
	JR	NZ,.store_slice			; DE >= 256 > 50: keep as-is
	LD	A,E
	CP	50
	JR	NC,.store_slice			; E >= 50: keep as-is
	LD	DE,50				; 1..49 -> clamp to the enforced minimum
.store_slice
	LD	(OPT_SLICE),DE
	XOR	A
	RET

; ------------------------------------------------------
; Function 18 - LISTEN.  A=channel, DE=local TCP port (1..65535).
; Arms the (closed) channel as the backend's one server socket; the
; consumer polls RECV to progress the accept (see F_RECV's .listen).
; ------------------------------------------------------
F_LISTEN
	CALL	CHECK_ASYNC_PEND
	JP	C,RET_BUSY
	CALL	CHECK_CHANNEL
	JP	C,RET_PARAM
	LD	(ARG_PORT),DE
	LD	A,(INITED)
	AND	A
	JP	Z,RET_STATE
	CALL	GET_CH_STATE
	AND	A
	JP	NZ,RET_STATE			; channel must be closed
	LD	A,(LISTEN_CH)
	CP	0xFF
	JP	NZ,RET_STATE			; only one listener at a time
	LD	HL,(ARG_PORT)
	LD	A,H
	OR	L
	JP	Z,RET_PARAM			; port 0 is not listenable
	LD	A,(ARG_CH)
	CALL	SELECT_CHANNEL
	LD	A,(ARG_CH)
	CALL	PEND_CLEAR_A
	LD	HL,(ARG_PORT)
	CALL	@TCP.LISTEN_INIT
	LD	A,(ARG_CH)
	LD	(LISTEN_CH),A
	LD	HL,(ARG_PORT)
	LD	(LISTEN_PORT),HL
	XOR	A
	LD	(LISTEN_ACCEPTED),A
	LD	A,3
	CALL	SET_CH_STATE
	XOR	A
	RET

; ------------------------------------------------------
; Function 19 - UNLISTEN.  A=channel (the currently listening one).
; Stops the server.  An already-accepted connection stays open as a
; normal channel; the consumer CLOSEs it separately when done.
; ------------------------------------------------------
F_UNLISTEN
	CALL	CHECK_ASYNC_PEND
	JP	C,RET_BUSY
	CALL	CHECK_CHANNEL
	JP	C,RET_PARAM
	LD	A,(LISTEN_CH)
	LD	HL,ARG_CH
	CP	(HL)
	JP	NZ,RET_STATE			; must be the currently-listening channel
	LD	A,0xFF
	LD	(LISTEN_CH),A
	LD	A,(LISTEN_ACCEPTED)
	OR	A
	JR	NZ,.done			; an accepted connection stays open
	XOR	A
	CALL	SET_CH_STATE
	LD	A,(ARG_CH)
	CALL	PEND_CLEAR_A
.done
	XOR	A
	RET

; ------------------------------------------------------
; Reserved slots 20..23.
; ------------------------------------------------------
F_NOTSUP
	JP	RET_NOTSUP

; ======================================================
; Shared exits.  Reached via JP C / JP Z, so CF is cleared
; explicitly: every UNET function returns status in A with CF=0.
; (The libman dispatcher drops the callee carry, but the Turbo
; Pascal LibCall propagates it.)
; ======================================================
RET_A						; A already set
	LD	(LAST_NERR),A
	OR	A
	RET	Z
	; Freeze the COMPLETE diagnostic at the moment of failure, which is
	; what docs/UNETRTL.md promises.  Only the tx bytes were captured;
	; stage, nerr, the TCP reason and the resolver reason were read live
	; by BUILD_LASTERR, so ANY later call -- a successful one included --
	; rewrote them and handed the consumer a mixed snapshot (a drained
	; RECV after a failed SEND turned "st=SEND nerr=07 tcp=08" into
	; "st=RECV nerr=00").  Formatting here is off the hot path: it runs
	; on error returns only and touches no hardware.  BUILD_LASTERR
	; clobbers the scratch registers, but several callers set their DE/IX
	; return values before jumping here.
	PUSH	AF
	PUSH	BC
	PUSH	DE
	PUSH	HL
	CALL	BUILD_LASTERR
	POP	HL
	POP	DE
	POP	BC
	POP	AF
	LD	(LASTERR_FROZEN),A		; A = nerr, non-zero here; flags untouched
	RET
RET_PARAM
	LD	A,NERR_PARAM
	JR	RET_A
RET_STATE
	LD	A,NERR_STATE
	JR	RET_A
RET_NOTSUP
	LD	A,NERR_NOTSUP
	JR	RET_A
RET_NONET
	LD	A,NERR_NONET
	JR	RET_A
RET_HW
	LD	A,NERR_HW
	JR	RET_A
RET_BUSY
	LD	A,NERR_BUSY
	JR	RET_A
; The success tail of eleven operations.  Image-budget helper; preserves
; DE and IX, which several of them return values in.
RET_OK
	XOR	A
	LD	(LAST_NERR),A
	RET
; The cancel tail of five operations: consume the latched cancel so the
; NEXT call does not inherit it, then report it.  Image-budget helper.
RET_CANCEL
	XOR	A
	LD	(@MAIN.CANCELLED),A
	LD	A,NERR_CANCEL
	JR	RET_A

; ======================================================
; Helpers
; ======================================================

; ------------------------------------------------------
; Channel/context helpers.
; ------------------------------------------------------
CHECK_CHANNEL
	CP	UNET_CHANNELS
	JR	NC,.bad
	LD	(ARG_CH),A
	OR	A
	RET
.bad
	SCF
	RET

; ------------------------------------------------------
; CHECK_ASYNC_PEND: refuse every transmitting/state-changing call
; except the resuming SEND and explicit cancellation while a SEND is
; suspended.  Completing the transaction from another call would
; lose its byte-count result, and a later SEND retry would duplicate
; stream bytes; see F_SEND's resume path.
;   Out: CF=0 no pend; CF=1 pend (caller returns NERR_BUSY).
;   A (the caller's channel argument) is preserved: every caller
;   feeds it straight into CHECK_CHANNEL next.  Clobbers L only --
;   safe, since every call site is the first thing in an ABI entry
;   point and HL is already consumed by the libman dispatcher.
; ------------------------------------------------------
CHECK_ASYNC_PEND
	LD	L,A
	LD	A,(APEND_CH)
	CP	0xFF
	LD	A,L				; restore; CP's Z/C survive LD
	RET	Z
	SCF
	RET

; CLOSE on the owner, or NETDONE, abandons the pending byte-count result.
; Mark the transport aborted so teardown sends RST instead of FIN.
CANCEL_PENDING
	LD	A,(APEND_CH)
	CP	0xFF
	RET	Z
	CALL	SELECT_CHANNEL
	LD	A,1
	LD	(TCP_ABORTED),A
	LD	A,0xFF
	LD	(APEND_CH),A
	RET

CH_STATE_ADDR
	LD	A,(ARG_CH)
	JR	CH_STATE_ADDR_A

CH_STATE_ADDR_A
	LD	HL,CH_STATE
	OR	A
	RET	Z
	INC	HL			; channel 1 may cross a 256-byte boundary
	RET

GET_CH_STATE
	CALL	CH_STATE_ADDR
	LD	A,(HL)
	RET

GET_CH_STATE_A
	CALL	CH_STATE_ADDR_A
	LD	A,(HL)
	RET

SET_CH_STATE
	PUSH	AF
	CALL	CH_STATE_ADDR
	POP	AF
	LD	(HL),A
	RET

; Map one channel's complete software-stack state into the libraries' working
; BSS.  With exactly two channels, swapping the working state with one
; inactive slot is smaller than keeping two snapshots.  This is memory-only
; and is safe with either ISA window state.
SELECT_CHANNEL
	LD	B,A
	LD	A,(ACTIVE_CH)
	CP	B
	RET	Z
	CP	UNET_CHANNELS
	JR	NC,.first
	PUSH	BC
	LD	HL,TCP_STATE
	LD	DE,@MAIN.CH_TCP_CTX
	LD	B,TCP_CTX_SIZE
	CALL	SWAP_BYTES
	; TCP_PORT_SALT is deliberately global: otherwise two channels opened
	; against one peer can choose the same local port.  Swap the reliable-send
	; and receive scratch after the two-byte salt as a second slice.
	LD	HL,TCP_ACK_WAIT_STATE
	LD	DE,@MAIN.CH_TCP_CTX + TCP_CTX_SIZE
	LD	B,TCP_SWAP_TAIL_SIZE	; NOT TCP_BSS_SIZE-0x28: the tail past
					; TCP_RECV_TIMEOUT is session-global
	CALL	SWAP_BYTES
	LD	HL,UDPLIB_REMOTE_IP
	LD	DE,@MAIN.CH_UDP_CTX
	LD	B,UDPLIB_BSS_SIZE
	CALL	SWAP_BYTES
	POP	BC
.first
	LD	A,B
	LD	(ACTIVE_CH),A
	RET

SWAP_BYTES
.loop
	LD	A,(DE)
	LD	C,(HL)
	LD	(HL),A
	LD	A,C
	LD	(DE),A
	INC	HL
	INC	DE
	DJNZ	.loop
	RET

PEND_LEN_ADDR_A
	LD	HL,@MAIN.CH_PEND_LEN
	OR	A
	RET	Z
	INC	HL
	INC	HL
	RET

PEND_OFF_ADDR_A
	LD	HL,@MAIN.CH_PEND_OFF
	OR	A
	RET	Z
	INC	HL
	INC	HL
	RET

PEND_BUF_ADDR_A
	LD	HL,@MAIN.CH_PEND_BUF
	OR	A
	RET	Z
	LD	DE,@MAIN.CH_PEND_SIZE
	ADD	HL,DE
	RET

CLOSED_ADDR_A
	LD	HL,@MAIN.CH_CLOSED
	OR	A
	RET	Z
	INC	HL
	RET

LOST_ADDR_A
	LD	HL,@MAIN.CH_LOST
	OR	A
	RET	Z
	INC	HL
	RET

PEND_CLEAR_A
	PUSH	AF
	CALL	PEND_LEN_ADDR_A
	XOR	A
	LD	(HL),A
	INC	HL
	LD	(HL),A
	INC	HL
	INC	HL
	INC	HL
	LD	(HL),A
	INC	HL
	LD	(HL),A
	POP	AF
	LD	E,A
	CALL	CLOSED_ADDR_A
	XOR	A
	LD	(HL),A
	INC	HL
	INC	HL
	LD	(HL),A
	LD	A,(FOREIGN_HINT)
	CP	E
	RET	NZ
	LD	A,0xFF
	LD	(FOREIGN_HINT),A
	RET

; Out: NZ if channel A has buffered bytes, orderly EOF or a ring hint.
; A terminal SEND failure (CH_CLOSED=2) reserves the slot until CLOSE,
; but an empty aborted queue has no receive work left to advertise.
; MUST preserve DE: both callers hold a return value there across the
; call -- BUILD_RECV_FLAGS carries RECV's byte count, F_STATUS carries
; the status word it is still assembling.  The pend length used to be
; read into DE as scratch, which silently overwrote both: RECV reported
; the OTHER channel's queued byte count as bytes received (a closing
; channel returned NERR_CLOSED with DE = the peer channel's pending
; length, so the app counted phantom bytes and read stale buffer), and
; STATUS lost UNET_ST_CONN.  Test the two length bytes through A
; instead, without using a scratch register pair.
PEND_HAS_A
	LD	C,A
	CALL	PEND_LEN_ADDR_A
	LD	A,(HL)
	INC	HL
	OR	(HL)			; NZ if either length byte is set
	PUSH	AF
	LD	A,C
	CALL	CLOSED_ADDR_A
	POP	AF
	RET	NZ			; queued bytes, even on an aborted stream
	BIT	0,(HL)			; orderly FIN only; terminal SEND is not pending RX
	RET	NZ
	LD	A,(FOREIGN_HINT)
	CP	C
	JR	NZ,.no_hint
	INC	A			; NZ: the queued ring head belongs to A
	RET
.no_hint
	XOR	A			; Z: no pending work for this channel
	RET

; TCP's pre-ACK sink. Accepted bytes are durable before RCV_NXT moves.
; Direct caller space is scoped to public RECV on this exact channel.
; Queue capacity is the unused tail; draining it completely resets offset.
PEER_CLOSED
	LD	A,(ACTIVE_CH)
	CALL	CLOSED_ADDR_A
	BIT	1,(HL)			; a late FIN cannot undo terminal SEND failure
	RET	NZ
	LD	(HL),1
	RET

DIRTY_ADDR_A
	LD	HL,WINDOW_DIRTY
	OR	A
	RET	Z
	INC	HL
	RET

RX_CAPACITY
	LD	A,(ACTIVE_CH)
	CALL	PEND_LEN_ADDR_A
	LD	E,(HL)
	INC	HL
	LD	D,(HL)
	PUSH	DE
	LD	A,(ACTIVE_CH)
	CALL	PEND_OFF_ADDR_A
	LD	E,(HL)
	INC	HL
	LD	D,(HL)
	POP	HL
	ADD	HL,DE
	EX	DE,HL
	LD	HL,@MAIN.CH_PEND_SIZE
	OR	A
	SBC	HL,DE
	LD	A,(RX_DIRECT_CH)
	LD	DE,ACTIVE_CH
	EX	DE,HL
	CP	(HL)
	EX	DE,HL
	RET	NZ
	LD	DE,(ARG_IX)
	ADD	HL,DE
	RET

; Used by every TCP header builder; no cached window can leak across channels.
RX_WINDOW
	PUSH	DE
	CALL	RX_CAPACITY
	LD	DE,2680
	OR	A
	SBC	HL,DE
	JR	C,.restore
	LD	HL,0
.restore
	ADD	HL,DE
	LD	A,H
	LD	(TCP_ADV_WIN_HI),A
	LD	A,L
	LD	(TCP_ADV_WIN_LO),A
	POP	DE
	RET

STORE_TCP_PAYLOAD
	; RX_SPLIT_DEST already read this payload into the caller's buffer.
	LD	A,(RX_DIRECT_HIT)
	OR	A
	JR	Z,.copy
	XOR	A
	LD	(RX_DIRECT_HIT),A
	LD	BC,(TCP_RX_DATA_LEN)
	CALL	ADVANCE_COPY_BC
	OR	A
	RET
.copy
	CALL	RX_CAPACITY
	LD	DE,(TCP_RX_DATA_LEN)
	OR	A
	SBC	HL,DE
	JR	NC,.fits
	ADD	HL,DE
	LD	(TCP_RX_DATA_LEN),HL
.fits
	LD	BC,(TCP_RX_DATA_LEN)
	LD	A,B
	OR	C
	RET	Z
	; RX_BUF is ordinary DLL memory by this point.  Close the ISA window
	; while copying as much as one Ethernet payload so interrupts are not
	; held off for the whole LDIR; TCP.RECV expects it open again on return.
	CALL	@ISA.ISA_CLOSE
	LD	HL,(TCP_RX_DATA_PTR)
	LD	(QUEUE_SRC),HL
	LD	(QUEUE_LEN),BC
	LD	A,(RX_DIRECT_CH)
	LD	HL,ACTIVE_CH
	CP	(HL)
	JR	NZ,.queue
	LD	HL,(ARG_IX)
	OR	A
	SBC	HL,BC
	JR	NC,.direct
	LD	BC,(ARG_IX)
.direct
	LD	A,B
	OR	C
	JR	Z,.queue
	LD	HL,(QUEUE_SRC)
	CALL	COPY_ARG_BC
	LD	HL,(QUEUE_LEN)
	OR	A
	SBC	HL,BC
	LD	(QUEUE_LEN),HL
.queue
	LD	BC,(QUEUE_LEN)
	LD	A,B
	OR	C
	JR	Z,.done
	LD	A,(ACTIVE_CH)
	CALL	PEND_LEN_ADDR_A
	LD	E,(HL)
	INC	HL
	LD	D,(HL)
	PUSH	DE
	EX	DE,HL
	ADD	HL,BC
	EX	DE,HL
	LD	A,(ACTIVE_CH)
	CALL	PEND_LEN_ADDR_A
	LD	(HL),E
	INC	HL
	LD	(HL),D
	LD	A,(ACTIVE_CH)
	CALL	PEND_OFF_ADDR_A
	LD	E,(HL)
	INC	HL
	LD	D,(HL)
	POP	HL
	ADD	HL,DE
	PUSH	HL
	LD	A,(ACTIVE_CH)
	CALL	PEND_BUF_ADDR_A
	POP	DE
	ADD	HL,DE
	EX	DE,HL
	LD	HL,(QUEUE_SRC)
	LDIR
.done
	CALL	@ISA.ISA_OPEN
	OR	A
	RET

; RX_SPLIT_DEST: RTL.READ_PACKET has read a frame's first 54 bytes into
; RX_BUF and asks where the rest goes.
;   In:  BC = bytes after the 54.   Out: HL = destination, BC = count.
; The payload of an in-order, option-free segment of the channel this
; public RECV serves goes straight to the caller's buffer when it fits
; the room left there: STORE_TCP_PAYLOAD then only accounts for it.
; Everything else -- another channel, options, SYN/RST, out-of-order or
; retransmitted data, UDP, ARP -- is read whole into RX_BUF as before.
; The caller's bytes past the returned count carry no promise, so a
; frame TCP later refuses may leave its payload there harmlessly.
; Trashes A, DE.
RX_SPLIT_DEST
	XOR	A
	LD	(RX_DIRECT_HIT),A
	LD	HL,@MAIN.RX_BUF + 54
	PUSH	HL
	PUSH	BC
	LD	A,(RX_DIRECT_CH)
	LD	HL,ACTIVE_CH
	CP	(HL)
	JR	NZ,.whole
	CALL	@TCP.IS_TCP_FROM_PEER	; CF=1: this channel's peer
	JR	NC,.whole
	LD	A,(@MAIN.RX_BUF + 14 + 20 + 12)
	CP	0x50			; data offset 5: no options
	JR	NZ,.whole
	LD	A,(@MAIN.RX_BUF + 14 + 20 + 13)
	AND	@TCP.TF_SYN | @TCP.TF_RST
	JR	NZ,.whole
	LD	HL,@MAIN.RX_BUF + 14 + 20 + 4
	LD	DE,TCP_RCV_NXT
	LD	B,4
.seq
	LD	A,(DE)
	CP	(HL)
	JR	NZ,.whole
	INC	HL
	INC	DE
	DJNZ	.seq
	LD	A,(@MAIN.RX_BUF + 14 + 2)
	LD	H,A
	LD	A,(@MAIN.RX_BUF + 14 + 3)
	LD	L,A
	LD	DE,40
	OR	A
	SBC	HL,DE			; HL = payload length by the IP header
	JR	C,.whole
	JR	Z,.whole
	EX	DE,HL
	POP	HL
	PUSH	HL
	OR	A
	SBC	HL,DE
	JR	C,.whole		; the frame does not hold it
	LD	HL,(ARG_IX)
	OR	A
	SBC	HL,DE
	JR	C,.whole		; more than the caller has room for
	POP	HL
	POP	HL
	LD	B,D
	LD	C,E
	LD	HL,(ARG_DE)
	LD	A,1
	LD	(RX_DIRECT_HIT),A
	RET
.whole
	POP	BC
	POP	HL
	RET

; Called by tcp_lib/udp_lib after a peeked frame did not match the selected
; context.  A foreign TCP frame is processed recursively under its owner's
; saved context, ACKed, and queued.  Other foreign frames remain protected by
; BNRY and make the outer RECV return XCHAN.
; In: A=1 TCP caller, A=2 UDP caller.
; Out: CF=0 not ours; CF=1/A=0 consumed, CF=1/A=1 leave queued in NIC.
HANDLE_FOREIGN_FRAME
	LD	A,(FOREIGN_BUSY)
	OR	A
	JP	NZ,.blocked
	LD	A,(ACTIVE_CH)
	CP	UNET_CHANNELS
	JP	NC,.not_ours
	LD	(FOREIGN_ORIG),A
	XOR	1
	LD	(FOREIGN_OWNER),A
	CALL	GET_CH_STATE_A
	AND	A
	JP	Z,.not_ours
	LD	(FOREIGN_PROTO),A	; owner protocol
	LD	A,(FOREIGN_OWNER)
	CALL	SELECT_CHANNEL
	LD	A,(FOREIGN_PROTO)
	CP	1
	JR	NZ,.check_udp
	CALL	@TCP.IS_TCP_FROM_PEER
	JP	NC,.restore_not_ours
	; A suspended SEND must observe its own ACK/FIN/RST when resumed.
	LD	A,(APEND_CH)
	LD	HL,FOREIGN_OWNER
	CP	(HL)
	JR	Z,.restore_blocked
	LD	A,1
	LD	(FOREIGN_BUSY),A
	LD	HL,1
	LD	(@TCP.RECV_TIMEOUT),HL
	CALL	@TCP.RECV
	JR	NC,.tcp_done
	LD	A,(TCP_STATE)
	CP	@TCP.ST_CLOSE_WAIT
	JR	Z,.tcp_done		; PEER_CLOSED already latched the FIN
	LD	A,(TCP_LAST_FAIL)
	CP	@TCP.F_RST
	JR	NZ,.tcp_done		; timeout/F_OTHER after a consumed pure ACK
	LD	A,(FOREIGN_OWNER)
	LD	HL,ARG_CH
	LD	C,(HL)
	LD	(HL),A
	PUSH	BC
	CALL	RELEASE_WITH_PENDING
	POP	BC
	LD	A,C
	LD	(ARG_CH),A
.tcp_done
	XOR	A
	LD	(FOREIGN_BUSY),A
	LD	A,0xFF
	LD	(FOREIGN_HINT),A
	LD	A,(FOREIGN_ORIG)
	CALL	SELECT_CHANNEL
	XOR	A
	SCF
	RET
.check_udp
	CALL	@UDP.MATCH
	JR	C,.restore_not_ours
	; A UDP datagram remains in the NIC ring.  RECV can switch channels and
	; deliver it without a fixed-size software defer buffer.
.restore_blocked
	LD	A,(FOREIGN_OWNER)
	LD	(FOREIGN_HINT),A
	LD	A,(FOREIGN_ORIG)
	CALL	SELECT_CHANNEL
.blocked
	LD	A,1
	SCF
	RET
.restore_not_ours
	LD	A,(FOREIGN_ORIG)
	CALL	SELECT_CHANNEL
.not_ours
	CALL	SYN_REMEMBER
	OR	A
	RET

; The caller is about to drop a frame no channel takes.  A SYN for the
; armed listener's port that comes while the listener is busy (an accepted
; connection, a handshake in progress, a blocking call on the other
; channel) is kept, and LISTEN_POLL answers it as soon as the listener is
; free.  Dropped, it would cost the client a SYN retransmission: a second.
; The latest such SYN wins.  The selected context's peer MSS is put back.
; Trashes A, BC, DE, HL.
SYN_REMEMBER
	LD	A,(LISTEN_CH)
	INC	A
	RET	Z				; no listener
	LD	DE,(LISTEN_PORT)
	CALL	@TCP.IS_TCP_SYN_TO_PORT
	RET	NC
	LD	HL,@MAIN.RX_BUF + 6		; source MAC
	LD	DE,SYN_MAC
	LD	BC,6
	LDIR
	LD	HL,@MAIN.RX_BUF + 14 + 12	; addresses, ports, sequence
	LD	C,16
	LDIR					; DE runs on into SYN_TUPLE
	LD	HL,(TCP_PEER_MSS)
	PUSH	HL
	CALL	@TCP.PARSE_PEER_MSS
	LD	HL,(TCP_PEER_MSS)
	LD	(SYN_MSS),HL
	POP	HL
	LD	(TCP_PEER_MSS),HL
	LD	A,1
	LD	(SYN_SLOT),A
	RET

; A blocking TCP operation cannot ask its caller to drain another channel.
; Consume its protected UDP head, reporting the UDP loss on the next RECV.
DROP_FOREIGN_UDP
	LD	A,(FOREIGN_OWNER)
	CALL	LOST_ADDR_A
	LD	(HL),1
	LD	A,0xFF
	LD	(FOREIGN_HINT),A
	JP	@TCP.COMMIT_RX

; Forget both contexts and their receive queues.  Used after NETINIT has
; closed the old links and reinitialised the card.
RESET_CHANNEL_STATE
	XOR	A
	LD	(CH_STATE),A
	LD	(CH_STATE+1),A
	LD	(SYN_SLOT),A			; a SYN from before NETINIT
	LD	HL,TCP_STATE
	LD	(HL),A
	LD	DE,TCP_STATE+1
	; = DLL_BSS_SIZE - BSS_TCP - 1.  Literal, NOT a computed
	; difference (relocation rule); recompute by hand and update
	; this comment's numbers whenever DLL_BSS_SIZE or BSS_TCP moves.
	; 0x0BF9 - 0x0083 - 1 = 0x0B75.
	LD	BC,0x0B75		; TCP BSS .. end of DLL BSS, minus first byte
	LDIR
	LD	A,0xFF			; 0xFF = no live context selected
	LD	(ACTIVE_CH),A
	LD	(FOREIGN_HINT),A
	RET
	ASSERT BSS_TCP + 1 + 0x0B75 == DLL_BSS_SIZE

; ------------------------------------------------------
; RELEASE_OR_REARM: close ARG_CH's channel slot, or -- if it is the
; currently-listening channel's ACCEPTED connection -- re-arm LISTEN
; on the same port instead (UNET_CAP_LISTEN's rendezvous contract:
; closing an accepted peer returns the server to listening).  A
; force-close of the listening channel while still unaccepted (state
; 3, e.g. NETDONE tearing down both channels) unarms the listener
; instead of leaving LISTEN_CH pointing at a now-closed channel.
; Drop-in replacement for "XOR A / CALL SET_CH_STATE".
; ------------------------------------------------------
RELEASE_OR_REARM
	LD	A,(LISTEN_CH)
	LD	HL,ARG_CH
	CP	(HL)
	JR	NZ,.close
	LD	A,(LISTEN_ACCEPTED)
	OR	A
	JR	Z,.unarm
	XOR	A
	LD	(LISTEN_ACCEPTED),A
	LD	HL,(LISTEN_PORT)
	CALL	@TCP.LISTEN_INIT
	LD	A,3
	JP	SET_CH_STATE
.unarm
	LD	A,0xFF
	LD	(LISTEN_CH),A
.close
	XOR	A
	JP	SET_CH_STATE

; Close one selected channel.  Idempotent; pending bytes are discarded.
; Out: A = NERR_OK, or NERR_HW when the FIN/RST never reached the wire,
; or NERR_TIMEOUT when the FIN went out but the peer never acknowledged
; it.  The channel is released in every case -- there is no local state
; left to retry from -- but the caller has to be able to SEE that the
; peer was not told, because a peer that never got the close keeps
; whatever the connection was holding until its own idle timeout.
CLOSE_CHANNEL
	XOR	A
	LD	(.err),A
	CALL	GET_CH_STATE
	AND	A
	JR	Z,.clear
	LD	A,(ARG_CH)
	CALL	SELECT_CHANNEL
	CALL	GET_CH_STATE
	CP	3
	JR	Z,.clear			; listening (or mid-handshake): nothing to FIN
	CP	2
	JR	Z,.udp
	CALL	@ISA.ISA_OPEN
	CALL	@TCP.CLOSE
	; The three ways a close fails call for three different answers:
	; F_SEND is the NIC refusing to transmit (hardware), F_CANCEL is
	; the user ending the FIN wait early, and F_TIMEOUT is a FIN that
	; went out and drew no answer.  The last two both mean "the peer
	; was not confirmed to have been told", but saying which is which
	; matters: a cancel is instant and self-inflicted, a timeout cost
	; 1.5 s and points at the link.  Latch the verdict into C first --
	; the CP below needs the flags.
	SBC	A,A				; CF -> 0xFF, else 0x00
	LD	C,A
	LD	A,(TCP_LAST_FAIL)
	LD	B,A
	CP	@TCP.F_CANCEL
	LD	A,NERR_CANCEL
	JR	Z,.status
	LD	A,B
	DEC	A				; F_SEND -> 0
	LD	A,NERR_HW
	JR	Z,.status
	LD	A,NERR_TIMEOUT
.status
	AND	C				; a clean close masks the code away
	LD	(.err),A
	CALL	@ISA.ISA_CLOSE
	JR	.clear
.udp
	CALL	@UDP.CLOSE
.clear
	CALL	RELEASE_WITH_PENDING
	LD	A,0
.err	EQU $-1
	RET

; Release ARG_CH and its queue consistently on close or peer reset.
RELEASE_WITH_PENDING
	CALL	RELEASE_OR_REARM
	LD	A,(ARG_CH)
	JP	PEND_CLEAR_A

; Close every channel; leave the NIC initialised.
CLOSE_LINK
	LD	A,(ARG_CH)
	PUSH	AF
	XOR	A
	LD	(ARG_CH),A
	CALL	CLOSE_CHANNEL
	; On the stack, not in a register: closing the second channel runs
	; the whole TCP engine, and every level of it uses BC.
	PUSH	AF				; first channel's status
	LD	A,1
	LD	(ARG_CH),A
	CALL	CLOSE_CHANNEL
	POP	BC				; B = first channel's status
	; Report whichever channel failed.  These are codes, not bit
	; flags: OR-ing NERR_HW with NERR_TIMEOUT would invent NERR_BUSY.
	OR	A
	JR	NZ,.status
	LD	A,B
.status
	LD	C,A
	POP	AF
	LD	(ARG_CH),A
	LD	A,C
	RET

; ------------------------------------------------------
; ENV_IS_UP: is the network configured?
; Accepts both the recommended marker (NET=RTL, published by
; NETCFG -i / IFUP) and the legacy state (no NET at all, but
; NET_IP and NET_MAC present) so a machine configured by an older
; build of the kit still works.
;   Out: CF=0 up; CF=1 not configured.  Trashes A, BC, DE, HL.
; ------------------------------------------------------
ENV_IS_UP
	CALL	ENV_BACKEND_OK
	RET	C
	LD	HL,ENVN_IP
	CALL	@NETENV.GET_RAW
	JR	C,.bad
	LD	HL,ENVN_MAC
	CALL	@NETENV.GET_RAW
	JR	C,.bad
	OR	A				; CF=0
	RET
.bad
	SCF
	RET

; Validate the optional NET backend marker without touching the address
; fields.  Missing NET remains compatible with configurations made by older
; builds; a present marker must select this backend explicitly.
ENV_BACKEND_OK
	LD	HL,ENVN_NET
	CALL	@NETENV.GET_RAW
	JR	C,.ok				; unset: legacy configuration
	LD	DE,VAL_RTL
	CALL	STRMATCH
	JR	NZ,.bad				; NET is set to something else
.ok
	OR	A				; CF=0
	RET
.bad
	SCF
	RET

; ------------------------------------------------------
; CHECK_HOST_PORT: validate the host (DE) and port (IX) strings
; stashed in ARG_DE / ARG_IX.  Out: CF=1 if either is bad.
; ------------------------------------------------------
CHECK_HOST_PORT
	LD	HL,(ARG_DE)
	LD	DE,MAX_HOST_LEN
	CALL	CHECK_STRARG
	RET	C
	LD	HL,(ARG_IX)
	LD	DE,MAX_PORT_LEN
	JP	CHECK_STRARG

; ------------------------------------------------------
; RESOLVE_AND_ARP: host string in ARG_DE -> JOB_IP, then the next hop
; -> JOB_MAC.  Opens and closes the ISA window.
;   Out: CF=0 ok; CF=1 with JOB_FAIL set and the diagnostic captured.
; RUN_JOB_CLOSE: the same for any job kind in A.
; ------------------------------------------------------
RESOLVE_AND_ARP
	LD	A,JOB_ROUTE
RUN_JOB_CLOSE
	CALL	RUN_JOB
	JP	NC,@ISA.ISA_CLOSE		; preserves AF
	JP	CAPTURE_AND_CLOSE		; preserves AF: CF=1

; ------------------------------------------------------
; RUN_JOB: one resolver/PING job in the WIN0 cold overlay.  The cold
; step (unetrtl_cold.asm JOB_STEP) decides; this loop sends the frames
; it builds and waits for replies, with the window CLOSED for the
; environment reads and the 1 ms ticks, as everywhere else.
;   In:  A = JOB_RESOLVE / JOB_ROUTE / JOB_PING; (ARG_DE) = host,
;        already validated by CHECK_STRARG; for PING, JB_PING = timeout.
;        ISA window closed.
;   Out: ISA window OPEN.  CF=0 ok: JOB_IP, and JOB_MAC (ROUTE, PING),
;        JB_PING = RTT (PING).  CF=1: JOB_FAIL = FAIL_* (coldctx.inc).
; ------------------------------------------------------
RUN_JOB
	PUSH	AF				; job kind = the start event
	; Stage the name where the cold page can read it: a caller string in
	; WIN0 is hidden while that page is mapped.  CHECK_STRARG bounded it;
	; bytes copied past its NUL are don't-care.
	LD	HL,(ARG_DE)
	LD	DE,@MAIN.TX_BUF
	LD	BC,MAX_HOST_LEN + 1
	LDIR
	; NET_DNS1 / NET_MASK / NET_GW, read on every job like the EXE
	; resolver does, into the job block; JB_FLAGS bit 2/1/0 = present.
	LD	HL,ENVN_DNS1
	LD	DE,JOB_BLOCK + JB_DNS
	CALL	.env
	LD	HL,ENVN_MASK
	LD	DE,JOB_BLOCK + JB_MASK
	CALL	.env
	LD	HL,ENVN_GW
	LD	DE,JOB_BLOCK + JB_GW
	CALL	.env
	CALL	@ISA.ISA_OPEN
	POP	BC				; B = start event
.step
	LD	IX,COLD_CTX
	XOR	A
	CALL	@WIN0COLD.RUN
	JR	C,.fail				; A = FAIL_* (no overlay: CF=1, A=0)
	OR	A
	RET	Z				; done, CF=0
	LD	A,B
	OR	C
	JR	Z,.next_frame
	LD	HL,@MAIN.TX_BUF
	CALL	@RTL.SEND_FRAME
	LD	B,EV_SENDFAIL
	JR	C,.step
.wait
	; Drain the ring back-to-back and tick only when it is empty or the
	; budget is spent (see icmp_lib.asm WAIT_REPLY): a broadcast burst
	; must not bury the reply.
	LD	A,RX_DRAIN_BUDGET
	LD	(RX_DRAIN_LEFT),A
.drain
	CALL	@RTL.RING_HAS_PACKET
	LD	B,EV_FRAME
	JR	NZ,.step
.tick
	CALL	@MAIN.TICK_AND_CHECK_KEY
	LD	A,FAIL_CANCEL
	JR	C,.fail
	LD	HL,(JOB_BLOCK + JB_TIMEOUT)
	DEC	HL
	LD	(JOB_BLOCK + JB_TIMEOUT),HL
	LD	A,H
	OR	L
	JR	NZ,.wait
	LD	B,EV_TIMEOUT
	JR	.step
.next_frame
	LD	HL,RX_DRAIN_LEFT
	DEC	(HL)
	JR	NZ,.drain
	JR	.tick
.fail
	OR	A
	JR	NZ,.code
	LD	A,FAIL_ARP			; the overlay is not loaded
.code
	LD	(JOB_FAIL),A
	SCF
	RET
.env
	CALL	@NETENV.GET_IP			; CF=1 unset or malformed
	LD	HL,JOB_BLOCK + JB_FLAGS
	CCF
	RL	(HL)
	RET

; ------------------------------------------------------
; MAP_RESOLVE_FAIL: JOB_FAIL -> NERR_*.
;   1 usage, 2 no NET_DNS1, 6 DNS parse/RCODE -> NERR_DNS
;   3 off-subnet with no gateway, 4 ARP timeout -> NERR_CONNECT
;     (the name may be fine; we cannot reach the next hop)
;   5 DNS timeout, 8 PING timeout -> NERR_TIMEOUT
;   7 cancelled -> NERR_CANCEL
;   9 PING echo not transmitted -> NERR_HW
; ------------------------------------------------------
MAP_RESOLVE_FAIL
	LD	A,(JOB_FAIL)
	CP	FAIL_CANCEL
	JP	Z,RET_CANCEL
	LD	HL,FAIL_NERR - 1
	ADD	A,L
	LD	L,A
	JR	NC,.nc
	INC	H
.nc
	LD	A,(HL)
	JP	RET_A
FAIL_NERR	DB NERR_DNS, NERR_DNS, NERR_CONNECT, NERR_CONNECT, NERR_TIMEOUT
		DB NERR_DNS, NERR_CANCEL, NERR_TIMEOUT, NERR_HW
	ASSERT	FAIL_USAGE == 1 && FAIL_NO_DNS == 2 && FAIL_NO_GW == 3
	ASSERT	FAIL_ARP == 4 && FAIL_DNS_TIMEOUT == 5 && FAIL_DNS_REPLY == 6
	ASSERT	FAIL_CANCEL == 7 && FAIL_PING_TIMEOUT == 8 && FAIL_PING_SEND == 9

; ------------------------------------------------------
; MAP_TCP_FAIL: TCP.LAST_FAIL -> NERR_*.
; F_SEND means RTL.SEND_FRAME itself failed, i.e. the NIC never put
; the segment on the wire - that is hardware, not a refused
; connection, so it maps to NERR_HW and LASTERR carries the TX stage.
; ------------------------------------------------------
MAP_TCP_FAIL
	LD	A,(TCP_LAST_FAIL)
	CP	@TCP.F_CANCEL
	JR	Z,.cancel
	CP	@TCP.F_SEND
	JR	Z,.hw
	LD	A,NERR_CONNECT
	JP	RET_A
.hw
	LD	A,NERR_HW
	JP	RET_A
.cancel
	JP	RET_CANCEL

; ------------------------------------------------------
; MAP_TCP_SEND_FAIL: SEND has one additional failure class:
; the NIC transmitted locally, but the cumulative peer ACK did not
; arrive after the bounded retransmits.  Report that as NERR_SEND,
; while retaining the hardware/cancel distinctions above.
;
; A peer FIN during that ACK wait is NOT that class and must not share
; the RST mapping below: the server may have answered (an HTTP 4xx that
; refuses the body it is still being sent) and then closed.  Those bytes
; are already queued by STORE_TCP_PAYLOAD and the deferred-close marker
; is already set by PEER_CLOSED, so this path only names the outcome --
; releasing the channel or clearing the queue here would destroy exactly
; the response the caller has to read.  RECV drains it and returns the
; final NERR_CLOSED; CLOSE/NETDONE releases this aborted channel.
; ------------------------------------------------------
MAP_TCP_SEND_FAIL
	LD	A,(TCP_LAST_FAIL)
	CP	@TCP.F_CANCEL
	JR	Z,.cancel
	CP	@TCP.F_SEND
	JR	Z,.hw
	CP	@TCP.F_CLOSED
	JR	Z,.peer_fin
	CP	@TCP.F_RST
	JR	Z,.closed
	LD	A,NERR_SEND
	JP	RET_A
.peer_fin
	LD	A,NERR_CLOSED
	JP	RET_A
.closed
	CALL	RELEASE_WITH_PENDING
	LD	A,NERR_CLOSED
	JP	RET_A
.hw
	LD	A,NERR_HW
	JP	RET_A
.cancel
	JP	RET_CANCEL

; ------------------------------------------------------
; CAPTURE_DIAG: snapshot TX stage/ISR/NCR/TPSR state for LASTERR.
; MUST be called with the ISA window OPEN; the formatting happens
; later, with the window closed.  Image-budget note: this used to
; also capture @RTL.SNAPSHOT_REGS's 10-byte CR/ISR/DCR/RCR/TCR/IMR/
; PSTART/PSTOP/BNRY/CURR dump into LASTERR's " regs=..." field; that
; field is gone (see BUILD_LASTERR) to make room for LISTEN.  Every
; EXE utility still prints the full register dump directly via its
; own @RTL.SNAPSHOT_REGS call on a real timeout (CLAUDE.md's
; diagnostic-output requirement is about that per-utility printing,
; not this DLL's optional LASTERR query API) -- this only shrinks
; what a DLL-based consumer's LASTERR call reports.
; ------------------------------------------------------
CAPTURE_DIAG
	LD	HL,RTL_TX_LAST_STAGE
	LD	DE,DIAG_TX
	LD	BC,4
	LDIR
	RET

; Common failure/success diagnostic tail.  All callers enter with ISA open.
CAPTURE_AND_CLOSE
	CALL	CAPTURE_DIAG
	JP	@ISA.ISA_CLOSE

; ------------------------------------------------------
; BUILD_LASTERR: format the captured diagnostic into LASTERR_BUF.
; Touches no hardware.
; ------------------------------------------------------
BUILD_LASTERR
	LD	DE,LASTERR_BUF
	LD	HL,S_RTL_HW
	CALL	APPEND
	LD	A,(@ISA.ISA_SLOT)
	ADD	A,'0'
	LD	(DE),A
	INC	DE
	LD	HL,S_SLASH_HASH
	CALL	APPEND
	; I/O base = window address - ISA_BASE_A
	LD	HL,(RTL_BASE_PTR)
	LD	A,H
	OR	L
	JR	Z,.no_base
	LD	BC,ISA_BASE_A
	OR	A
	SBC	HL,BC
	LD	A,H
	CALL	@UTIL.FORMAT_HEX_A
	LD	A,L
	CALL	@UTIL.FORMAT_HEX_A
	JR	.stage
.no_base
	LD	HL,S_NONE
	CALL	APPEND
.stage
	LD	HL,S_ST
	CALL	APPEND
	LD	A,(STAGE)
	CALL	APPEND_STAGE
	LD	HL,S_NERR
	CALL	APPEND
	LD	A,(LAST_NERR)
	CALL	@UTIL.FORMAT_HEX_A
	LD	HL,S_TCP
	CALL	APPEND
	LD	A,(TCP_LAST_FAIL)
	CALL	@UTIL.FORMAT_HEX_A
	LD	HL,S_RES
	CALL	APPEND
	LD	A,(JOB_FAIL)
	CALL	@UTIL.FORMAT_HEX_A
	LD	HL,S_TX
	CALL	APPEND
	LD	B,4
	LD	HL,DIAG_TX
.tx_loop
	LD	A,(HL)
	INC	HL
	PUSH	BC
	PUSH	HL
	CALL	@UTIL.FORMAT_HEX_A
	POP	HL
	POP	BC
	DEC	B
	JR	Z,.term
	LD	A,'/'
	LD	(DE),A
	INC	DE
	JR	.tx_loop
.term
	XOR	A
	LD	(DE),A
	RET

; APPEND: copy the ASCIIZ at HL to (DE), DE past the last char.
; Trashes A, HL.  The NUL is not written.
APPEND
	LD	A,(HL)
	AND	A
	RET	Z
	LD	(DE),A
	INC	DE
	INC	HL
	JR	APPEND

; APPEND_STAGE: A = ST_* -> mnemonic at (DE).
APPEND_STAGE
	CP	ST_COUNT
	JR	C,.ok
	XOR	A				; unknown: report NONE
.ok
	LD	L,A
	LD	H,0
	ADD	HL,HL
	LD	BC,STAGE_TABLE
	ADD	HL,BC
	LD	A,(HL)
	INC	HL
	LD	H,(HL)
	LD	L,A
	JP	APPEND

; ------------------------------------------------------
; COPY_LIMITED: copy the ASCIIZ at HL to (DE), at most BC bytes
; INCLUDING the terminator.  BC=0 is rejected by the callers.
; ------------------------------------------------------
COPY_LIMITED
	DEC	BC				; reserve room for the NUL
.loop
	LD	A,B
	OR	C
	JR	Z,.term
	LD	A,(HL)
	AND	A
	JR	Z,.term
	LD	(DE),A
	INC	HL
	INC	DE
	DEC	BC
	JR	.loop
.term
	XOR	A
	LD	(DE),A
	RET

; ------------------------------------------------------
; STRMATCH: compare the ASCIIZ at HL with the one at DE.
;   Out: ZF=1 if equal.  Trashes A, DE, HL.
; ------------------------------------------------------
STRMATCH
	LD	A,(DE)
	LD	B,A
	LD	A,(HL)
	CP	B
	RET	NZ
	AND	A
	RET	Z				; both terminated: equal
	INC	HL
	INC	DE
	JR	STRMATCH

; ------------------------------------------------------
; PARSE_U16: ASCIIZ decimal at HL -> HL.
;   Out: CF=0 ok; CF=1 on an empty string, a non-digit or overflow.
; Trashes A, BC, DE.
;
; Deliberately local rather than @CMDL.PARSE_U16: cmdline_lib is
; ~440 bytes of argv machinery for one number conversion, and
; sjasmplus has no dead-code elimination.
; ------------------------------------------------------
PARSE_U16
	LD	DE,0
	LD	A,(HL)
	AND	A
	JR	Z,.bad				; empty string
.loop
	LD	A,(HL)
	AND	A
	JR	Z,.done
	SUB	'0'
	JR	C,.bad
	CP	10
	JR	NC,.bad
	; DE = DE*10 + digit, rejecting a 16-bit overflow
	PUSH	HL
	LD	H,D
	LD	L,E
	ADD	HL,HL				; x2
	JR	C,.ovf
	ADD	HL,HL				; x4
	JR	C,.ovf
	ADD	HL,DE				; x5
	JR	C,.ovf
	ADD	HL,HL				; x10
	JR	C,.ovf
	LD	E,A
	LD	D,0
	ADD	HL,DE
	JR	C,.ovf
	EX	DE,HL
	POP	HL
	INC	HL
	JR	.loop
.ovf
	POP	HL
.bad
	SCF
	RET
.done
	EX	DE,HL
	OR	A				; CF=0
	RET

; ------------------------------------------------------
; Caller-buffer validation.  Matches the frozen ABI contract in
; unet.inc: WIN0 pointers are accepted -- mapping a caller-owned page
; over DSS/system memory there, and restoring it safely, is entirely
; the caller's duty, not this backend's to police.  Window 3 (the ISA
; aperture) and the DLL's own window are still rejected: a buffer
; there is not merely risky, it is physically the wrong data (the ISA
; window swaps under us mid-call, and our own window holds our code
; and BSS, not the caller's).  Out: CF=1 invalid.  Preserves BC, DE, HL.
; ------------------------------------------------------
CHECK_BUF
	LD	A,H
	AND	0xC0
	CP	0xC0
	JR	Z,.bad				; window 3: ISA (any H in 0xC0..0xFF)
	LD	A,(WIN_BASE)
	XOR	H
	AND	0xC0
	JR	Z,.bad				; our own window
	OR	A				; CF=0
	RET
.bad
	SCF
	RET

; CHECK_BUF_RANGE: both ends of [HL, HL+BC-1] must be usable, and
; the range must not wrap past 0xFFFF.  BC=0 checks the start only.
;   Out: CF=1 invalid.  Trashes A, BC, HL.
CHECK_BUF_RANGE
	CALL	CHECK_BUF
	RET	C
	LD	A,B
	OR	C
	RET	Z				; empty: CF=0 from OR
	DEC	BC
	ADD	HL,BC
	RET	C				; wrapped
	JP	CHECK_BUF

; CHECK_STRARG: the string at HL must start and terminate inside a
; usable window and be at most DE bytes long (this bounds what the
; resolver and the frame builders have to cope with).
;   Out: CF=1 invalid.  Preserves HL.  Trashes A, B, DE.
CHECK_STRARG
	CALL	CHECK_BUF
	RET	C
	PUSH	HL
	INC	DE				; the NUL may sit at max+1
.scan
	LD	A,(HL)
	AND	A
	JR	Z,.ends
	INC	HL
	DEC	DE
	LD	A,D
	OR	E
	JR	NZ,.scan
	POP	HL
	SCF					; too long
	RET
.ends
	CALL	CHECK_BUF			; terminator still in range
	POP	HL
	RET

; ======================================================
; Literals
; ======================================================
LIT_RTL		DB "RTL",0
LIT_EMPTY	DB 0

ENVN_NET	DB "NET",0
VAL_RTL		DB "RTL",0
ENVN_IP		DB "NET_IP",0
ENVN_MASK	DB "NET_MASK",0
ENVN_GW		DB "NET_GW",0
ENVN_MAC	DB "NET_MAC",0
ENVN_DNS1	DB "NET_DNS1",0
ENVN_DNS2	DB "NET_DNS2",0
ENVN_IPSRC	DB "NET_IP_SRC",0
ENVN_NTP	DB "NET_NTP",0
ENVN_TZ		DB "NET_TZ",0
ENVN_RTL_HW	DB "NET_RTL_HW",0

; GETINFO fields 1..12 (field 0 is the backend literal).  Zero means
; "no equivalent on this backend" -> empty string: 8 = SSID and
; 9 = BAUD are Wi-Fi properties.
INFO_NAME_TABLE
	DW ENVN_IP, ENVN_MASK, ENVN_GW, ENVN_MAC, ENVN_DNS1, ENVN_DNS2
	DW ENVN_IPSRC, 0, 0, ENVN_NTP, ENVN_TZ, ENVN_RTL_HW
INFO_FIELD_COUNT	EQU 13

S_RTL_HW	DB "RTL hw=",0
S_SLASH_HASH	DB "/#",0
S_NONE		DB "none",0
S_ST		DB " st=",0
S_NERR		DB " nerr=",0
S_TCP		DB " tcp=",0
S_RES		DB " res=",0
S_TX		DB " tx=",0

; Stage mnemonics for LASTERR.
ST_NONE		EQU 0
ST_NETINIT	EQU 1
ST_CONNECT	EQU 2
ST_SEND		EQU 3
ST_RECV		EQU 4
ST_UDPOPEN	EQU 5
ST_RESOLVE	EQU 6
ST_PING		EQU 7
ST_COUNT	EQU 8

STAGE_TABLE
	DW S_ST_NONE, S_ST_NETINIT, S_ST_CONNECT, S_ST_SEND
	DW S_ST_RECV, S_ST_UDPOPEN, S_ST_RESOLVE, S_ST_PING
S_ST_NONE	DB "NONE",0
S_ST_NETINIT	DB "NETINIT",0
S_ST_CONNECT	DB "CONNECT",0
S_ST_SEND	DB "SEND",0
S_ST_RECV	DB "RECV",0
S_ST_UDPOPEN	DB "UDPOPEN",0
S_ST_RESOLVE	DB "RESOLVE",0
S_ST_PING	DB "PING",0

; ======================================================
; State.  Initialised data inside the image, so every l_load
; resets it; only the big buffers live in the DS block.
; ======================================================
WIN_BASE	DB 0			; top 2 bits of our load address
INITED		DB 0			; NETINIT completed
CH_STATE	DB 0,0			; per channel: 0 closed, 1 TCP, 2 UDP
ACTIVE_CH	DB 0xFF			; context currently mapped into tcp/udp BSS
ARG_CH		DB 0			; channel argument of the call in progress
CANCEL_MODE	DB 0			; SETOPT CANCELKEYS
STAGE		DB 0			; ST_* of the last operation
LAST_NERR	DB 0			; last status returned
ARG_A		DB 0
ARG_DE		DW 0
ARG_IX		DW 0
ARG_IY		DW 0
ARG_PORT	DW 0
ARG_LPORT	DW 0
COPY_LEN	DW 0
DIAG_TX		DW 0,0			; RTL_TX_LAST_STAGE.. snapshot (CAPTURE_DIAG)
	; FOREIGN_ORIG/OWNER/PROTO are set fresh at the top of every
	; HANDLE_FOREIGN_FRAME call.  FOREIGN_BUSY is the one dispatcher byte
	; that must persist between calls (the foreign-frame reentrancy
	; guard); never alias it with call scratch.
FOREIGN_ORIG	DB 0
FOREIGN_OWNER	DB 0
FOREIGN_PROTO	DB 0
FOREIGN_HINT	DB 0xFF			; channel owning the current NIC ring head
FOREIGN_BUSY	DB 0			; reentrancy guard
	; UNET_CAP_ASYNCSEND: OPT_SLICE is the SETOPT SENDSLICE value (0 =
	; blocking, the default).  APEND_CH is 0xFF when no SEND is
	; suspended, else the channel a resume must match; APEND_BUF/LEN
	; are the resume-contract reference (the caller's original DE/IX).
	; Everything else the resumed SEND needs is TCP state.
RX_DIRECT_CH	DB 0xFF
RX_DIRECT_HIT	DB 0			; RX_SPLIT_DEST -> STORE_TCP_PAYLOAD
WINDOW_DIRTY	DB 0,0
OPT_SLICE	DW 0
APEND_CH	DB 0xFF
APEND_BUF	DW 0
APEND_LEN	DW 0
	; UNET_CAP_LISTEN: LISTEN_CH is 0xFF when no channel is listening,
	; else the channel armed by F_LISTEN (CH_STATE 3).  LISTEN_PORT is
	; that channel's port, kept so CLOSE can re-arm the same TCB after
	; an accepted connection ends.  LISTEN_ACCEPTED distinguishes the
	; listening channel's two live CH_STATE==1 meanings: a peer was
	; accepted from it (STATUS must OR in UNET_ST_ACCEPT) vs an
	; ordinary CONNECTed channel that happens to be channel LISTEN_CH.
LISTEN_CH	DB 0xFF
LISTEN_PORT	DW 0
LISTEN_ACCEPTED	DB 0
	; One SYN for the listener that came while it could not take it
	; (SYN_REMEMBER): the source MAC, then the IPv4 addresses, ports and
	; sequence number exactly as in the frame, then the MSS option.
	; SYN_MAC and SYN_TUPLE are copied with one running pointer.
	; SYN_RCVD_AGE counts LISTEN_POLL calls and 1 ms ticks since the
	; last SYN+ACK, so it tells how long a handshake has gone unanswered.
SYN_SLOT	DB 0			; 1 = SYN_MAC..SYN_MSS hold a SYN
SYN_MAC		DS 6, 0
SYN_TUPLE	DS 16, 0
SYN_MSS		DW 0
SYN_RCVD_AGE	DW 0
JOB_FAIL	DB 0			; FAIL_* of the last resolver/PING job
QUEUE_CH	EQU ARG_A
	; Queueing can run inside F_SEND.
	; ARG_IY/ARG_PORT are unused by SEND and are no longer needed by RECV
	; once a fresh segment is being queued, so they are safe shared scratch.
QUEUE_SRC	EQU ARG_IY
QUEUE_LEN	EQU ARG_PORT

LASTERR_BUF	EQU DLL_BSS + BSS_LASTERR
LASTERR_FROZEN	EQU DLL_BSS + BSS_LASTERR_FROZEN	; 0 until the first failed call
	; Parameter block for WIN0COLD.RUN (src/include/coldctx.inc).  A
	; static table: libman relocates these words with the rest of the
	; image, so it is valid from l_load on with no code to fill it.
COLD_CTX	DW @MAIN.TX_BUF, @MAIN.OUR_IP, @RTL.READ_PACKET
		DW @ARP.ANSWER_REQUEST, JOB_BLOCK
	ASSERT	CCTX_SIZE == 10
	; Resolver/PING job block (coldctx.inc JB_*), read and written by the
	; cold step through COLD_CTX.
JOB_BLOCK	EQU DLL_BSS + BSS_JOB
JOB_IP		EQU JOB_BLOCK + JB_IP
JOB_MAC		EQU JOB_BLOCK + JB_MAC

	ENDMODULE

; ======================================================
; Reused kit libraries, in the same order the apps use: the modules
; that force USE_UTIL_* flags (netenv_lib, cmdline_lib) must precede
; util.asm, or the helpers they need are gated out.
; ======================================================
	INCLUDE "netenv_lib.asm"
	INCLUDE "isa.asm"
	INCLUDE "util.asm"
	INCLUDE "rtl8019.asm"
	INCLUDE "arp_lib.asm"
	; resolve_lib, dns_lib and icmp_lib are NOT included: RUN_JOB drives
	; their DLL counterpart in the WIN0 cold blob (unetrtl_cold.asm).
	INCLUDE "tcp_lib.asm"
	INCLUDE "udp_lib.asm"
	INCLUDE "win0cold.asm"

; The whole L1 image is a 32-byte header, this code image, and one
; relocation bit per code byte.  0x38C7 is the exact largest code image
; for which 32 + size + ceil(size/8) still fits libman's 16 KiB window.
	DISPLAY "DLL image free bytes: ", /D, DLL_IMAGE_ORIGIN + 0x38C7 - $
	ASSERT $ <= DLL_IMAGE_ORIGIN + 0x38C7
