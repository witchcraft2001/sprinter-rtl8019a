; ======================================================
; Project-wide runtime BSS memory map.
;
; All zero-filled work buffers used by the kit's libraries
; and apps live in directly-addressable Z80 RAM above the
; loaded image and below the 0xC000 banking window.
; sjasmplus does NOT emit bytes for these regions, so they
; stay out of the .EXE on disk -- they are pure runtime
; state, initialized by the code that uses them.
;
; The map is fixed and shared by every utility. Two libraries
; whose buffers overlap MUST NOT be active in the same EXE.
; When adding a new buffer or a new combination of libraries,
; update this map.
; ======================================================

	IFNDEF	_MEMMAP_INC
	DEFINE	_MEMMAP_INC

; ----- BSS relocation bases ------------------------------
;
; Every address below is <base> + offset.  Executables take the
; defaults and keep the historical absolute map byte for byte.
;
; A libman DLL cannot use absolute 0xA000..0xAFFF: that range sits
; inside window 2, and libman may pack another library into the same
; 16 KB page, so anything past the declared image length may belong
; to somebody else.  src/dll/*.asm therefore sets LIBBSS_CUSTOM and
; points these bases at labels inside its own in-image DS block
; BEFORE including this file.  See the header of src/dll/unetrtl.asm.
;
; Rule for anything derived from these: sizes must be literals, never
; a difference of two addresses.  In a relocatable image the two
; assembler passes are 0x100 apart and such a difference would be
; marked for relocation.
	IFNDEF	LIBBSS_CUSTOM
LIBBSS_BASE		EQU 0xA000	; util + rtl driver + netenv
CMDL_BSS_BASE		EQU 0xA100	; cmdline_lib
RESOLVE_BSS_BASE	EQU 0xA900	; resolve_lib
TCP_BSS_BASE		EQU 0xAA00	; tcp_lib
UDP_BSS_BASE		EQU 0xAA40	; udp_lib   (0xAA26..0xAAFF was free)
ICMP_BSS_BASE		EQU 0xAA60	; icmp_lib
	ENDIF

; ----- Shared library BSS (0xA000..0xAFFF) ---------------

; util.asm: 4-byte hex-print scratch.
UTIL_HBUF		EQU LIBBSS_BASE + 0x000

; util.asm: 4-byte scratch for PRINT_DEC_32 (long-division work).
UTIL_DEC32_SCRATCH	EQU LIBBSS_BASE + 0x004

; util.asm: throughput-metric state, used by USE_UTIL_TPUT.
;   START   = transfer start time (24-bit seconds-of-day, LE)
;   ELAPSED = transfer duration  (24-bit seconds, LE)
; UTIL_HBUF is reused as a 4-byte stash of the bytes-transferred
; argument across the multiple PRINT_DEC_32 calls in TPUT_REPORT
; (each of which destroys UTIL_DEC32_SCRATCH).  UTIL_DEC32_SCRATCH
; in turn doubles as both the SECONDS_OF_DAY accumulator (during
; TPUT_NOW) and the in-place dividend / quotient for DIV32_BY_DE
; (during rate calc) -- safe because the steps are sequential.
UTIL_TPUT_START		EQU LIBBSS_BASE + 0x008	; 3 bytes
UTIL_TPUT_ELAPSED	EQU LIBBSS_BASE + 0x00B	; 3 bytes

; Shared RX wait-loop drain counter (1 byte).  Wait loops in the
; apps/libraries pull packets back-to-back while the ring is
; non-empty, paying the slow per-tick delay+SCANKEY only when the
; ring drains empty or this budget is spent.  Only one wait loop is
; ever active at a time within an EXE, so a single shared byte is
; safe.  Lives in the otherwise-unused tail of the util scratch gap.
RX_DRAIN_LEFT		EQU LIBBSS_BASE + 0x00E	; 1 byte
; Max packets pulled back-to-back before forcing a tick (key/timeout
; poll).  Sized to drain the byte-mode RX ring (PSTOP-PSTART = 26
; pages, so at most ~26 minimum-size frames) in one pass.  Bounds Esc
; latency to ~budget x one DMA read.
RX_DRAIN_BUDGET		EQU 32

; rtl8019.asm: 10-byte register snapshot scratch.
RTL_REG_SNAPSHOT	EQU LIBBSS_BASE + 0x010

; rtl8019.asm: 2-byte runtime chip-window base address (e.g.
; 0xC300 for I/O 0x300, 0xC280 for 0x280).  Loaded by
; RTL.INIT_BASE from the N_NET_RTL_IOBASE env var or via auto-
; scan of NE2000 candidate bases.  Driver functions read this
; into IX on entry and access registers as (IX + RTL_xxx_OFF).
RTL_BASE_PTR		EQU LIBBSS_BASE + 0x01A

; rtl8019.asm: last transmit state, captured without DSS calls so
; a caller can print it after closing the ISA window.
RTL_TX_LAST_STAGE	EQU LIBBSS_BASE + 0x01C	; state/error code (see rtl8019.asm)
RTL_TX_LAST_ISR		EQU LIBBSS_BASE + 0x01D	; raw ISR at completion/failure
RTL_TX_LAST_TSR		EQU LIBBSS_BASE + 0x01E	; raw page-0 TSR
RTL_TX_LAST_CR		EQU LIBBSS_BASE + 0x01F	; raw CR

; netenv_lib: 256-byte GETENV value buffer.
; NOTE (pre-existing, unrelated to the DLL): 0x020 + 256 = 0x120, so the
; tail of this buffer overlaps CMDL_ARGC/CMDL_ARGV at +0x100.  Harmless
; today because every app finishes CMDL parsing before it reads env, and
; because real NET_* values are short.  Left as-is deliberately: moving
; CMDL_BSS_BASE would change the EXE map and break the byte-identity gate
; this parameterization is verified with.  The DLL pulls neither buffer.
	IFDEF	UNET_DLL
; Environment reads happen outside live RX processing; durable bytes are queued.
NETENV_VAL_BUF		EQU @MAIN.RX_BUF
	ELSE
NETENV_VAL_BUF		EQU LIBBSS_BASE + 0x020
	ENDIF
NETENV_VAL_BUF_SIZE	EQU 256

; cmdline_lib: entry-time DSS command-line pointer + ARGC +
; ARGV[16] (32 bytes) + CONSUMED[16].  DSS supplies the pointer
; in IX; every argument-taking app stores it in CMDL_SOURCE_PTR
; as its very first START instruction, before any CALL/RST DSS.
CMDL_ARGC		EQU CMDL_BSS_BASE + 0x00
CMDL_ARGV		EQU CMDL_BSS_BASE + 0x01
CMDL_CONSUMED		EQU CMDL_BSS_BASE + 0x21
CMDL_SOURCE_PTR		EQU CMDL_BSS_BASE + 0x31	; 2 bytes

; rtl8019.asm: SEND_FRAME retry/read-back state.  Kept outside the
; executable image (rather than local DW/DB storage in the driver).
	IFDEF	UNET_DLL
RTL_WORK_BASE	EQU	LIBBSS_BASE + 0x020
	ELSE
RTL_WORK_BASE	EQU	LIBBSS_BASE + 0x134
	ENDIF
RTL_TX_SOURCE_PTR	EQU RTL_WORK_BASE + 0x000	; 2 bytes, caller's frame buffer
RTL_TX_LENGTH		EQU RTL_WORK_BASE + 0x002	; 2 bytes
RTL_TX_RETRY_LEFT	EQU RTL_WORK_BASE + 0x004	; 1 byte
; RTL_SOFT_RESET: how RTL.RESET is allowed to reach the NE2000 board
; reset port at BASE+0x1F.  Some NE2000 clones stall the ISA cycle on
; that port, and a bus cycle that never completes cannot be timed out
; in software -- the machine simply dies, with no diagnostic.  Three
; states (NET.CFG RTL_RESET= -> env NET_RTL_RESET -> here):
;   RTL_RESET_HARD (0)  pulse BASE+0x1F, the standard NE2000 bring-up
;   RTL_RESET_SOFT (1)  never touch BASE+0x1F; stop the core via CR
;   RTL_RESET_AUTO (2)  default: hard only if the chip identifies as a
;                       genuine Realtek RTL8019AS, soft otherwise
; RESET resolves AUTO in place (writes back 0 or 1) so the ID probe
; runs once per session and apps can report which path was taken.
; Placed in the 0x139..0x13F gap so LIBBSS_SIZE -- and with it every
; literal BSS offset in src/dll/unetrtl.asm -- stays unchanged.
RTL_SOFT_RESET	EQU RTL_WORK_BASE + 0x005	; 1 byte
RTL_RESET_HARD	EQU 0
RTL_RESET_SOFT	EQU 1
RTL_RESET_AUTO	EQU 2
; RTL_CHIP_KIND: what RTL.RESET's ID probe found, cached for the rest
; of the session.  Separate from RTL_SOFT_RESET on purpose: that one is
; a policy the user can force through NET.CFG, this one is a property of
; the silicon.  Page 3 (9346CR, CONFIG0..4) is a Realtek extension --
; a UM9003 answers there with a copy of page 1 -- so the TX path's PHY
; capture is skipped on a clone.  Same 0x139..0x13F gap, so LIBBSS_SIZE
; and every literal BSS offset in src/dll/unetrtl.asm stay unchanged.
RTL_CHIP_KIND	EQU RTL_WORK_BASE + 0x006	; 1 byte
RTL_CHIP_UNKNOWN	EQU	0			; not probed (UNETRTL.DLL: always)
RTL_CHIP_REALTEK	EQU	1			; page-0 8019ID0/ID1 read 'Pp'
RTL_CHIP_CLONE	EQU 2			; anything else: no page 3
; RTL_BNRY_SHADOW: the driver's own copy of BNRY.  The receive path
; reads the ring position from here, never from the chip: a missed
; ISA read cycle returns a stray value (NICREG saw ring page numbers
; leak into unrelated reads), and an in-range stray BNRY sent
; READ_PACKET to the wrong page.  The chip register is still written
; on every commit -- it is what keeps the receive DMA off unread
; frames.  Same 0x139..0x13F gap, LIBBSS_SIZE unchanged.
RTL_BNRY_SHADOW	EQU RTL_WORK_BASE + 0x007	; 1 byte
; Runtime packet-RAM layout and remote-write policy.  These bytes occupy the
; historical gap and keep the DLL relocation map and LIBBSS_SIZE unchanged.
RTL_CARD_FLAGS	EQU RTL_WORK_BASE + 0x008	; bit0=NE1000, bit7=env
RTL_TPSR_PAGE	EQU RTL_WORK_BASE + 0x009
RTL_PSTART_PAGE	EQU RTL_WORK_BASE + 0x00A
RTL_PSTOP_PAGE	EQU RTL_WORK_BASE + 0x00B
RTL_TX_VERIFY_BUF	EQU RTL_WORK_BASE + 0x00C	; 42 bytes read back from NIC packet RAM
RTL_TX_VERIFY_SIZE	EQU 42
RTL_TX_LAST_CLDA	EQU RTL_WORK_BASE + 0x036	; 2 bytes, page-0 CLDA0/1 after TX
RTL_RX_TO_TX_PENDING	EQU RTL_WORK_BASE + 0x038	; 1 byte, successful RX since last TX
RTL_TX_CFG0_PRE	EQU RTL_WORK_BASE + 0x039	; page-3 CONFIG0 immediately before TXP
RTL_TX_CFG3_PRE	EQU RTL_WORK_BASE + 0x03A	; page-3 CONFIG3 immediately before TXP
RTL_TX_CFG0_POST	EQU RTL_WORK_BASE + 0x03B	; page-3 CONFIG0 after PTX/TXE
RTL_TX_CFG3_POST	EQU RTL_WORK_BASE + 0x03C	; page-3 CONFIG3 after PTX/TXE
RTL_TX_LAST_NCR	EQU RTL_WORK_BASE + 0x03D	; page-0 collision count for last TX
RTL_TX_LAST_TPSR	EQU	RTL_WORK_BASE + 0x03E	; page-2 read-back of TX start page before TXP
; RX-ring overflow counter (saturating at 255).  A non-zero value
; tells a stalled transfer apart from a peer that simply went
; quiet.  Cleared by INIT_BASE.
RTL_RX_OVW_COUNT	EQU	RTL_WORK_BASE + 0x03F	; 1 byte
; RCR value the app configured via INIT_NORMAL.  RECOVER_OVERFLOW
; must restore exactly this after its stop/restart (NICTX runs
; RCR=0, the TCP utilities RCR_AB).  INIT_BASE defaults it to
; RCR_AB for code paths that touch recovery before INIT_NORMAL.
RTL_RCR_SHADOW	EQU RTL_WORK_BASE + 0x040	; 1 byte
; SEND_FRAME/WAIT_PTX failure counter (saturating at 255).
; Printed by the app failure dumps next to ovw: separates a deaf
; receiver (tx=0, silence) from a dead transmitter (tx>0, our
; ACKs never leave).  Cleared by INIT_BASE.
RTL_TX_FAIL_COUNT	EQU	RTL_WORK_BASE + 0x041	; 1 byte

; SEND_FRAME_SG payload descriptor (IFDEF UNET_DLL only; harmless
; unused scratch in EXE builds, so it is not gated here).  TX_HDR_LEN
; separates the header region (built in TX_BUF) from the caller's own
; payload region so VERIFY_TX_PREFIX/DMA_WRITE_SG can treat them as
; two independently-retryable descriptors instead of one copied buffer.
RTL_TX_HDR_LEN	EQU RTL_WORK_BASE + 0x042	; 2 bytes
RTL_TX_PAY_PTR	EQU RTL_WORK_BASE + 0x044	; 2 bytes
RTL_TX_PAY_LEN	EQU RTL_WORK_BASE + 0x046	; 2 bytes

; Total span of the LIBBSS_BASE region (util + rtl + netenv + rtl tx).
	IFDEF	UNET_DLL
LIBBSS_SIZE		EQU 0x068
	ELSE
LIBBSS_SIZE		EQU 0x17C
	ENDIF

; netcfg_lib: parsed-field outputs + 1024-byte file read
; buffer.  Active only in NETCFG.EXE -- no other utility
; includes netcfg_lib.
NETCFG_OUR_MAC		EQU 0xA200	; 6 bytes
NETCFG_OUR_IP		EQU 0xA206	; 4 bytes
NETCFG_NETMASK		EQU 0xA20A	; 4 bytes
NETCFG_GATEWAY		EQU 0xA20E	; 4 bytes
NETCFG_DNS1		EQU 0xA212	; 4 bytes
NETCFG_DNS2		EQU 0xA216	; 4 bytes
NETCFG_NTP		EQU 0xA21A	; 32 bytes
NETCFG_DHCP_MODE	EQU 0xA23C	; 1 byte (1 if IP=DHCP, 0 otherwise)
NETCFG_LOAD_FH		EQU 0xA23B	; 1 byte
NETCFG_LOAD_FILL	EQU 0xA23D	; 2 bytes: bytes held in NETCFG_LOAD_BUF
NETCFG_LOAD_SKIP	EQU 0xA23F	; 1 byte: 1 = drop the first (partial) line
; Parser scratch placed BEFORE the big file buffer so the buffer
; can be enlarged without colliding.
NETCFG_TMP_IP		EQU 0xA240	; 4 bytes (parser scratch)
NETCFG_TMP_MAC		EQU 0xA244	; 6 bytes (parser scratch)
NETCFG_OUR_RTL_HW	EQU 0xA24A	; 8 bytes ASCIIZ "S/#HHH" or empty
NETCFG_OUR_RTL_RESET	EQU 0xA252	; 1 byte flag: 1 = RTL_RESET=SOFT
NETCFG_OUR_RTL_TYPE	EQU 0xAEF6	; 8 bytes ASCIIZ NE1000/NE2000 or empty
NETCFG_PATH_BUF		EQU 0xA254	; 280 bytes: "<appdir>\NET.CFG",0 (APPINFO)
; TZ is stored and published as raw ASCII text ("[+|-]H[H][:MM]", empty =
; UTC): only NTP.EXE parses it into hours/minutes.  Placed in the free gap
; ahead of the big file buffer (old NETCFG_TZ, a single signed byte at
; 0xA23A wedged between NETCFG_NTP and NETCFG_LOAD_FH, had no room to grow
; in place and could not hold minutes).
NETCFG_TZ_STR		EQU 0xA36C	; 8 bytes ASCIIZ, e.g. "+5:30"
; File read buffer.  NETCFG.LOAD streams NET.CFG through it in
; whole-line chunks, so the file may be any size; only a single line
; longer than 2047 bytes is cut (its tail is dropped, never parsed as a
; key).  The one-shot read it replaced silently lost every key past
; byte 2047 -- TZ=/NTP= at the end of a commented file.  NETCFG.EXE
; pulls no other big-buffer library, so 0xA380..0xAB80 is free here
; and stays below APP_BSS_BASE (0xB000).
NETCFG_LOAD_BUF		EQU 0xA380	; 2048 bytes
NETCFG_LOAD_BUF_SIZE	EQU 2048

; netcfg_write.asm (NETCFG -w interactive wizard): per-field edit buffers
; and the canonical-file serialization scratch.  Active only in NETCFG.EXE,
; under IFDEF USE_NETCFG_WRITE.  Placed right after NETCFG_LOAD_BUF (which
; ends at 0xAB80): no other library NETCFG.EXE pulls uses this range, and
; it stays below APP_BSS_BASE (0xB000).
NETCFGW_HW		EQU 0xAB80	; 12 bytes ASCIIZ "S/#HHH"
NETCFGW_RESET		EQU 0xAB8C	; 8 bytes ASCIIZ AUTO|SOFT|HARD
NETCFGW_MAC		EQU 0xAB94	; 18 bytes ASCIIZ aa:bb:cc:dd:ee:ff
NETCFGW_IP		EQU 0xABA6	; 16 bytes ASCIIZ dotted quad or DHCP
NETCFGW_MASK		EQU 0xABB6	; 16 bytes ASCIIZ dotted quad
NETCFGW_GW		EQU 0xABC6	; 16 bytes ASCIIZ dotted quad
NETCFGW_DNS1		EQU 0xABD6	; 16 bytes ASCIIZ dotted quad
NETCFGW_DNS2		EQU 0xABE6	; 16 bytes ASCIIZ dotted quad
NETCFGW_TZ		EQU 0xABF6	; 8 bytes ASCIIZ "[+|-]H[H][:MM]"
NETCFGW_NTP		EQU 0xABFE	; 32 bytes ASCIIZ hostname
NETCFGW_EDIT		EQU 0xAC1E	; 64 bytes: PROMPT_FIELD input scratch
; NETCFGW_STATE: PROMPT_FIELD bookkeeping (must survive DSS_PUTCHAR/WAITKEY,
; which trash A/BC/IY) plus validator scratch.  Layout (see netcfg_write.asm):
;   +0  LABEL_PTR (2)     +2  DEST_PTR (2)      +4  VALIDATOR_PTR (2)
;   +6  CAP (1)           +7  FLAGS (1)         +8  EFFCAP (1)
;   +9  EDITLEN (1)       +10 OVERFLOW (1)      +11 KEYCHAR (1)
;   +12 SCRATCH_IP (4, also reused as TZ NEG/HOURS/MINS)
;   +16 SCRATCH_MAC (6)   +22 PATH_PTR (2)
NETCFGW_STATE		EQU 0xAC5E	; 24 bytes: wizard control-flow state
NETCFGW_WRITE_BUF	EQU 0xAC76	; canonical NET.CFG text before write
NETCFGW_WRITE_BUF_SIZE	EQU 640
NETCFGW_TYPE		EQU NETCFGW_WRITE_BUF + NETCFGW_WRITE_BUF_SIZE ; 8 bytes
NETCFGW_PROBED_HW	EQU APP_BSS_BASE + 560	; 12-byte last successful probe address
NETCFGW_PROBE_VALID	EQU APP_BSS_BASE + 572	; 1 byte
NETCFGW_PROBE_PINNED	EQU APP_BSS_BASE + 573	; 1 byte
; Upper bound on the serialized canonical file: header comments (140) plus
; one "KEY=value\r\n" line per field, sized from the field buffers above
; plus their key names and separators.
NETCFGW_CANONICAL_MAX	EQU 140 + 16+16+17+27+20+25+25+22+22+12+37
	ASSERT NETCFGW_CANONICAL_MAX <= NETCFGW_WRITE_BUF_SIZE
	ASSERT NETCFGW_TYPE + 8 <= APP_BSS_BASE

; dhcp_lib: parsed-field outputs.  Active only in IFUP.EXE.
DHCP_XID		EQU 0xA800	; 4 bytes (transaction id, host order)
DHCP_MSG_TYPE		EQU 0xA804	; 1 byte (option 53 from reply)
DHCP_OFFERED_IP		EQU 0xA805	; 4 bytes (yiaddr from OFFER/ACK)
DHCP_SERVER_ID		EQU 0xA809	; 4 bytes (option 54)
DHCP_MASK		EQU 0xA80D	; 4 bytes (option 1)
DHCP_ROUTER		EQU 0xA811	; 4 bytes (option 3)
DHCP_DNS1		EQU 0xA815	; 4 bytes (option 6, first)
DHCP_DNS2		EQU 0xA819	; 4 bytes (option 6, second)
DHCP_LEASE_SECS		EQU 0xA81D	; 4 bytes (option 51, BE)

; resolve_lib: private BSS for hostname-or-IP resolution
; (DNS A query helper).  Active only in apps that pull
; resolve_lib (PING / UDPTEST / TFTP / NTP).
RESOLVE_DNS_IP		EQU RESOLVE_BSS_BASE + 0x00	; 4 bytes
RESOLVE_NEXT_HOP_IP	EQU RESOLVE_BSS_BASE + 0x04	; 4 bytes
RESOLVE_NEXT_HOP_MAC	EQU RESOLVE_BSS_BASE + 0x08	; 6 bytes
RESOLVE_NET_MASK	EQU RESOLVE_BSS_BASE + 0x0E	; 4 bytes
RESOLVE_NET_GW		EQU RESOLVE_BSS_BASE + 0x12	; 4 bytes
RESOLVE_HAS_MASK	EQU RESOLVE_BSS_BASE + 0x16	; 1 byte
RESOLVE_HAS_GW		EQU RESOLVE_BSS_BASE + 0x17	; 1 byte
RESOLVE_XID_HI		EQU RESOLVE_BSS_BASE + 0x18	; 1 byte
RESOLVE_XID_LO		EQU RESOLVE_BSS_BASE + 0x19	; 1 byte
RESOLVE_TIMEOUT_LEFT	EQU RESOLVE_BSS_BASE + 0x1A	; 2 bytes
RESOLVE_QFRAME_LEN	EQU RESOLVE_BSS_BASE + 0x1C	; 2 bytes
RESOLVE_DNS_MSG_PTR	EQU RESOLVE_BSS_BASE + 0x1E	; 2 bytes
RESOLVE_DNS_MSG_LEN	EQU RESOLVE_BSS_BASE + 0x20	; 2 bytes
RESOLVE_IP_TOTAL	EQU RESOLVE_BSS_BASE + 0x22	; 2 bytes
RESOLVE_UDP_LEN		EQU RESOLVE_BSS_BASE + 0x24	; 2 bytes
RESOLVE_DEST_PTR	EQU RESOLVE_BSS_BASE + 0x26	; 2 bytes (caller's output IP buffer)
RESOLVE_ARP_RETRY_LEFT	EQU RESOLVE_BSS_BASE + 0x28	; 1 byte

; Maximum DNS query/reply Ethernet frame size.  Apps that
; pull resolve_lib must size their TX_BUF region to at
; least this many bytes so the resolver can build a query.
RESOLVE_MAX_FRAME	EQU 320

; tcp_lib: single-session TCP state.  Active only in apps
; that pull tcp_lib (WGET, future FTP).  Sequence numbers
; stored in network (big-endian) byte order to simplify
; wire-format reads/writes.
TCP_STATE		EQU TCP_BSS_BASE + 0x00	; 1 byte (CLOSED/SYN_SENT/...)
TCP_REMOTE_IP		EQU TCP_BSS_BASE + 0x01	; 4 bytes (set by caller)
TCP_REMOTE_MAC		EQU TCP_BSS_BASE + 0x05	; 6 bytes (next-hop, caller ARPs)
TCP_REMOTE_PORT_HI	EQU TCP_BSS_BASE + 0x0B	; 1 byte (BE)
TCP_REMOTE_PORT_LO	EQU TCP_BSS_BASE + 0x0C	; 1 byte (BE)
TCP_LOCAL_PORT_HI	EQU TCP_BSS_BASE + 0x0D	; 1 byte (BE)
TCP_LOCAL_PORT_LO	EQU TCP_BSS_BASE + 0x0E	; 1 byte (BE)
TCP_SND_NXT		EQU TCP_BSS_BASE + 0x10	; 4 bytes (BE)
TCP_SND_UNA		EQU TCP_BSS_BASE + 0x14	; 4 bytes (BE)
TCP_RCV_NXT		EQU TCP_BSS_BASE + 0x18	; 4 bytes (BE)
TCP_TIMEOUT_LEFT	EQU TCP_BSS_BASE + 0x1C	; 2 bytes
TCP_LAST_FAIL		EQU TCP_BSS_BASE + 0x1E	; 1 byte
TCP_TX_LEN		EQU TCP_BSS_BASE + 0x20	; 2 bytes (last TX segment size)
TCP_RX_DATA_PTR		EQU TCP_BSS_BASE + 0x22	; 2 bytes (-> data inside RX_BUF)
TCP_RX_DATA_LEN		EQU TCP_BSS_BASE + 0x24	; 2 bytes (data byte count)
; Ephemeral-port salt, deliberately OUTSIDE the TCP_CTX_SIZE swap
; block: it must evolve monotonically across every OPEN (including
; FTP's ctrl/data context swaps), never travel with a saved
; context.  Never initialized: the power-on/previous-run RAM
; content is the entropy seed, mixed with R on every OPEN.
TCP_PORT_SALT		EQU TCP_BSS_BASE + 0x26	; 2 bytes

; Synchronous SEND/retransmit scratch.  Also outside TCP_CTX_SIZE because
; the option is currently enabled only by the one-session UNETRTL DLL.
; ACK_WAIT_RX_PENDING may remain live after SEND returns, so a future
; context-swapping consumer must move this state into its saved context.
TCP_ACK_WAIT_STATE	EQU TCP_BSS_BASE + 0x28	; 0 idle, 1 ACK wait, 2 RX pending
TCP_ACK_WAIT_TARGET	EQU TCP_BSS_BASE + 0x29	; 4 bytes (BE cumulative ACK target)
TCP_SEND_SEQ		EQU TCP_BSS_BASE + 0x2D	; 4 bytes (BE sequence used by retries)
TCP_SEND_RETRY_LEFT	EQU TCP_BSS_BASE + 0x31	; 1 byte
TCP_RECV_UNACKED	EQU TCP_BSS_BASE + 0x32	; 1 byte (full-context DLL build)
TCP_RECV_TIMEOUT	EQU TCP_BSS_BASE + 0x33	; 2 bytes (one-shot override)
; Milliseconds left in the CURRENT SEND_ATTEMPTS attempt (USE_TCP_ASYNCSEND).
; Inside the swap tail like the rest of the ACK-wait scratch above: an
; ASYNCSEND transaction can be resumed after SELECT_CHANNEL swapped to
; the other channel and back, so the remaining per-attempt budget must
; travel with the channel, not live as session-global scratch.
TCP_ATTEMPT_MS_LEFT	EQU TCP_BSS_BASE + 0x35	; 2 bytes
; Multichannel (USE_TCP_MULTICHAN): BUILD_ACK's advertised window
; becomes runtime state here instead of the fixed TCP_RECV_WIN_HI/LO
; constant, so an ACK built while processing a FOREIGN channel's
; segment (HANDLE_FOREIGN_FRAME in unetrtl.asm) can tell the truth
; about that channel's real one-segment pend-queue capacity instead
; of claiming the full normal window and inviting an overrun the ring
; then cannot drain (see HANDLE_FOREIGN_FRAME for the full story).
; Session-GLOBAL scratch around one nested call, never part of a
; channel's saved context.  Defaults to TCP_RECV_WIN_HI/LO; reset in
; RESET_CHANNEL_STATE and restored there after every foreign ACK.
; Being outside TCP_CTX_SIZE is NOT sufficient to keep it out of a
; context swap: SELECT_CHANNEL swaps a SECOND slice starting at
; TCP_ACK_WAIT_STATE, and these two bytes sit at the far end of the
; BSS, inside it.  TCP_SWAP_TAIL_SIZE below stops that slice short of
; them -- do not size it from TCP_BSS_SIZE.  (Swapping them made every
; channel opened second inherit the zeroed slot's window 0, so its
; very first ACK advertised a closed window and the peer stalled after
; the in-flight bytes.)
	IFDEF	UNET_DLL
TCP_PEER_WIN	EQU	TCP_BSS_BASE + 0x37 ; host order, from last fresh ACK
TCP_WL1	EQU	TCP_BSS_BASE + 0x39 ; network-order sequence
TCP_WL2	EQU	TCP_BSS_BASE + 0x3D ; network-order ACK
TCP_PEER_MSS	EQU	TCP_BSS_BASE + 0x41 ; host order: peer's SYN MSS, 64..1460
TCP_ADV_LAST	EQU	TCP_BSS_BASE + 0x43 ; host order: last window we advertised
TCP_PERSIST_INTERVAL	EQU	TCP_BSS_BASE + 0x45 ; 1000, 2000, 4000 ms
TCP_PERSIST	EQU	TCP_BSS_BASE + 0x47
TCP_PROBE_LIVE	EQU	TCP_BSS_BASE + 0x48
TCP_ABORTED	EQU	TCP_BSS_BASE + 0x49
TCP_ADV_WIN_HI		EQU TCP_BSS_BASE + 0x4A
	ELSE
TCP_ADV_WIN_HI		EQU TCP_BSS_BASE + 0x37	; 1 byte
TCP_ADV_WIN_LO		EQU TCP_BSS_BASE + 0x38	; 1 byte
	ENDIF
	IFDEF	UNET_DLL
TCP_ADV_WIN_LO	EQU	TCP_BSS_BASE + 0x4B
	ENDIF

; SELECT_CHANNEL swaps the reliable-send tail up to (but excluding)
; TCP_ADV_WIN_HI/LO. DLL tail includes peer window, WL1/WL2, persist and
; abort state; ordinary EXE maps keep their historical 15-byte slice.
	IFDEF	UNET_DLL
TCP_SWAP_TAIL_SIZE	EQU	34
	ELSE
TCP_SWAP_TAIL_SIZE	EQU 15		; 0x28..0x36

	ENDIF

; Total per-session TCP state size; copied wholesale by
; TCP.SAVE_CTX / TCP.RESTORE_CTX so apps can multiplex
; multiple sessions sequentially (FTP control + data).
; Literal, NOT a difference of two addresses: in a relocatable DLL
; image the operands would be relocated and the size would be wrong.
TCP_CTX_SIZE		EQU 38		; 0x26: TCP_STATE .. TCP_RX_DATA_LEN+1

; Entire tcp_lib BSS span including non-context scratch above.
; Literal for relocatable DLL builds; never derive this from addresses.
	IFDEF	UNET_DLL
TCP_BSS_SIZE	EQU	76
	ELSE
TCP_BSS_SIZE		EQU 57		; 0x39 bytes

	ENDIF

; tcp_lib max outgoing Ethernet frame: 14 + 20 + 20 + 536-byte send chunk
; = 590 bytes.  Apps that pull tcp_lib must size TX_BUF
; region to at least this.
TCP_MAX_FRAME		EQU 600

; udp_lib: connected-UDP session state.  Active only in code that
; pulls udp_lib (currently the UNET DLL).
UDPLIB_REMOTE_IP		EQU UDP_BSS_BASE + 0x00	; 4 bytes
UDPLIB_REMOTE_MAC		EQU UDP_BSS_BASE + 0x04	; 6 bytes (next-hop)
UDPLIB_REMOTE_PORT		EQU UDP_BSS_BASE + 0x0A	; 2 bytes (host order)
UDPLIB_LOCAL_PORT		EQU UDP_BSS_BASE + 0x0C	; 2 bytes (host order)
UDPLIB_PAYLOAD_PTR		EQU UDP_BSS_BASE + 0x0E	; 2 bytes
UDPLIB_PAYLOAD_LEN		EQU UDP_BSS_BASE + 0x10	; 2 bytes
UDPLIB_TIMEOUT_LEFT	EQU UDP_BSS_BASE + 0x12	; 2 bytes
UDPLIB_RX_LEN		EQU UDP_BSS_BASE + 0x14	; 2 bytes
UDPLIB_LAST_FAIL		EQU UDP_BSS_BASE + 0x16	; 1 byte
UDPLIB_RX_FLAGS		EQU UDP_BSS_BASE + 0x17	; 1 byte (bit0 truncated)
UDPLIB_BSS_SIZE		EQU 0x18

; udp_lib max payload: the standard IPv4/Ethernet UDP datagram ceiling
; (14 + 20 + 8 + 1472 = 1514, the largest frame that still fits an
; untagged Ethernet MTU).  Matches the frozen ABI's own stated limit
; (unet.inc: length > 1472 -> NERR_PARAM).  Sending this size requires
; zero-copy TX (SEND_FRAME_SG, IFDEF UNET_DLL in rtl8019.asm) so the
; payload never has to be copied into @MAIN.TX_BUF; a non-DLL caller
; that still assembles the whole frame in TX_BUF must size TX_BUF to
; UDPLIB_MAX_FRAME itself (no EXE app pulls udp_lib today, so this
; has no byte-identity impact on the shipped utilities).
UDPLIB_MAX_PAYLOAD		EQU 1472
UDPLIB_MAX_FRAME		EQU 1514

; icmp_lib: echo request/reply state.  Active only in code that
; pulls icmp_lib (currently the UNET DLL).
ICMPLIB_TARGET_IP		EQU ICMP_BSS_BASE + 0x00	; 4 bytes
ICMPLIB_TARGET_MAC		EQU ICMP_BSS_BASE + 0x04	; 6 bytes (next-hop)
ICMPLIB_SEQ		EQU ICMP_BSS_BASE + 0x0A	; 2 bytes
ICMPLIB_TIMEOUT_LEFT	EQU ICMP_BSS_BASE + 0x0C	; 2 bytes
ICMPLIB_PAYLOAD_LEN	EQU ICMP_BSS_BASE + 0x0E	; 1 byte
ICMPLIB_LAST_FAIL		EQU ICMP_BSS_BASE + 0x0F	; 1 byte
ICMPLIB_BSS_SIZE		EQU 0x10

; icmp_lib max outgoing frame: 14 + 20 + 8 + payload(<=255) = 297.
ICMPLIB_MAX_FRAME		EQU 300

; pagemem.asm: state for a single allocated paged-RAM block.
; Apps that pull pagemem (currently WGET) get a 32 KB buffer
; backed by 2 paged frames; the cap below is set generously so
; the helper can grow without touching memmap.
;   BLOCK_ID  byte (0xFF = no block held)
;   PHYS      PAGEMEM_MAX_PAGES bytes -- physical page numbers
;             cached at ALLOC time (queried via BIOS EMM_FN4)
;             so callers can program the PAGE0..3 ports directly
;             without further BIOS/DSS calls.
PAGEMEM_BLOCK_ID	EQU 0xAB00	; 1 byte
PAGEMEM_PHYS		EQU 0xAB01	; PAGEMEM_MAX_PAGES bytes

; file_lib: scratch for OPEN_OUTPUT path support.  When the
; supplied filename includes '/' or '\\', file_lib stages the
; directory part in FILE_DIR_BUF, CHDIRs there, creates the
; file with just the basename, and restores CWD from
; FILE_SAVED_CWD before returning.  128 bytes each is enough
; for the DSS path conventions.
FILE_SAVED_CWD		EQU 0xAC00	; 128 bytes
FILE_DIR_BUF		EQU 0xAC80	; 128 bytes

; file_lib OPEN_APPEND (USE_FILE_APPEND): prior size of the
; reopened file (4-byte LE) + handle scratch for the seek.
FILE_APPEND_SIZE	EQU 0xAD00	; 4 bytes
FILE_FH_SCRATCH		EQU 0xAD04	; 1 byte
; Set by OPEN_OUTPUT_ORC when the user answers Cancel, so the
; caller can exit quietly (EX_CANCEL) instead of reporting an
; I/O error.  Cleared at every OPEN_OUTPUT_ORC entry.
FILE_CANCELLED		EQU 0xAD05	; 1 byte

; tcp_bulk.asm (USE_TCP_BULK_SEND, EXE builds only): sliding-window
; sender state.  Outside the swapped TCP context on purpose: WIN/MSS
; describe the most recently opened connection, the rest one BULK_SEND
; call.  Stream offsets are host-order 16-bit values.
TCP_BULK_BSS_BASE	EQU 0xAD10
TCP_BULK_UNA32		EQU TCP_BULK_BSS_BASE + 0x00	; 4 bytes BE: SND.UNA
TCP_BULK_ISS		EQU TCP_BULK_BSS_BASE + 0x04	; 2: low 16 bits of seq at offset 0
; +0x06..+0x13 are cleared together at BULK_SEND entry (BULK_ZERO_LEN).
TCP_BULK_UNA		EQU TCP_BULK_BSS_BASE + 0x06	; 2: oldest unacknowledged offset
TCP_BULK_NXT		EQU TCP_BULK_BSS_BASE + 0x08	; 2: next offset to transmit
TCP_BULK_MAX		EQU TCP_BULK_BSS_BASE + 0x0A	; 2: highest offset transmitted
TCP_BULK_FILL		EQU TCP_BULK_BSS_BASE + 0x0C	; 2: end of producer data in ring
TCP_BULK_END		EQU TCP_BULK_BSS_BASE + 0x0E	; 2: FILL + FIN once EOF is seen
TCP_BULK_RECOVER	EQU TCP_BULK_BSS_BASE + 0x10	; 2: MAX when recovery began
TCP_BULK_DUPACKS	EQU TCP_BULK_BSS_BASE + 0x12	; 1
TCP_BULK_EOF		EQU TCP_BULK_BSS_BASE + 0x13	; 1
TCP_BULK_FIN		EQU TCP_BULK_BSS_BASE + 0x14	; 1: caller asked for FIN
TCP_BULK_RETRY		EQU TCP_BULK_BSS_BASE + 0x15	; 1
TCP_BULK_WIN		EQU TCP_BULK_BSS_BASE + 0x16	; 2: peer window (host order)
TCP_BULK_MSS		EQU TCP_BULK_BSS_BASE + 0x18	; 2: peer MSS (host order)
TCP_BULK_RTO		EQU TCP_BULK_BSS_BASE + 0x1A	; 2: ms
TCP_BULK_RTO_LEFT	EQU TCP_BULK_BSS_BASE + 0x1C	; 2: ms
TCP_BULK_QUANTUM	EQU TCP_BULK_BSS_BASE + 0x1E	; 2: last RECV budget
TCP_BULK_LEN		EQU TCP_BULK_BSS_BASE + 0x20	; 2: segment being built
TCP_BULK_ACK		EQU TCP_BULK_BSS_BASE + 0x22	; 2: ACK as a stream offset
TCP_BULK_BSS_SIZE	EQU 0x24
	ASSERT TCP_BULK_BSS_BASE >= FILE_CANCELLED + 1
	ASSERT TCP_BULK_BSS_BASE + TCP_BULK_BSS_SIZE <= 0xAE00

; ----- Per-app private BSS (0xB000+) ---------------------

; tcp_ooo.asm: the DLOOO3-only two-slot out-of-order TCP receive queue.
; It lives in the private WIN2 page claimed by the large direct client,
; below the ordinary APP_BSS area.  No EXE contains these zero bytes.
; The optional code is deliberately limited to MSS 1460 / RXWIN 4380:
; two complete maximum payloads fit here, while the third is the ordinary
; RX_BUF fragment which fills the hole.
TCP_OOO_BASE		EQU 0x8000
TCP_OOO_SLOT_SIZE	EQU 1460
TCP_OOO_SLOT0_DATA	EQU TCP_OOO_BASE
TCP_OOO_SLOT1_DATA	EQU TCP_OOO_BASE + 1460
TCP_OOO_META_BASE	EQU TCP_OOO_BASE + 2920
; Per slot: USED(1), SEQ(4, BE), LEN(2, LE), FIN(1).
TCP_OOO_META_SIZE	EQU 8
TCP_OOO_SLOT0_META	EQU TCP_OOO_META_BASE
TCP_OOO_SLOT1_META	EQU TCP_OOO_META_BASE + TCP_OOO_META_SIZE
TCP_OOO_SAVED		EQU TCP_OOO_META_BASE + 16	; saturating u16
TCP_OOO_DELIVERED	EQU TCP_OOO_META_BASE + 18	; saturating u16
TCP_OOO_NOSPACE		EQU TCP_OOO_META_BASE + 20	; saturating u16
TCP_OOO_MAX_USED	EQU TCP_OOO_META_BASE + 22	; high-water mark (0..2)
TCP_OOO_USED_NOW	EQU TCP_OOO_META_BASE + 23	; current occupied slots
TCP_OOO_TEMP_PTR	EQU TCP_OOO_META_BASE + 24	; 2 bytes
TCP_OOO_TEMP_LEN	EQU TCP_OOO_META_BASE + 26	; 2 bytes
TCP_OOO_TEMP_FLAGS	EQU TCP_OOO_META_BASE + 28	; 1 byte
TCP_OOO_TEMP_DELTA	EQU TCP_OOO_META_BASE + 29	; 2 bytes, from RCV_NXT
TCP_OOO_TEMP_END	EQU TCP_OOO_META_BASE + 31	; 2 bytes, exclusive
TCP_OOO_SLOT_DELTA	EQU TCP_OOO_META_BASE + 33	; 2 bytes
TCP_OOO_SLOT_END	EQU TCP_OOO_META_BASE + 35	; 2 bytes, exclusive
TCP_OOO_DUP		EQU TCP_OOO_META_BASE + 37
TCP_OOO_OVERLAP	EQU TCP_OOO_META_BASE + 39
TCP_OOO_BADLEN		EQU TCP_OOO_META_BASE + 41
TCP_OOO_OOWIN		EQU TCP_OOO_META_BASE + 43
TCP_OOO_BADFRAME	EQU TCP_OOO_META_BASE + 45
TCP_OOO_ACKFAIL	EQU TCP_OOO_META_BASE + 47
TCP_OOO_RESULT	EQU TCP_OOO_META_BASE + 49	; 0=empty, 2=ACK failure
TCP_OOO_WORK_META	EQU TCP_OOO_META_BASE + 51	; 2-byte pointer
TCP_OOO_WORK_DATA	EQU TCP_OOO_META_BASE + 53	; 2-byte pointer
TCP_OOO_BSS_SIZE	EQU 55
	ASSERT TCP_OOO_SLOT1_DATA + TCP_OOO_SLOT_SIZE = TCP_OOO_META_BASE
	ASSERT TCP_OOO_META_BASE + TCP_OOO_BSS_SIZE <= 0x8C00

; DLTUNE direct-client window state, never used by DLL builds.
TCP_TUNE_EDGE		EQU TCP_OOO_META_BASE + 64
TCP_TUNE_WMAX		EQU TCP_OOO_META_BASE + 68
TCP_TUNE_ACK_MODE	EQU TCP_OOO_META_BASE + 70
TCP_TUNE_CAND		EQU TCP_OOO_META_BASE + 71
TCP_TUNE_TMP		EQU TCP_OOO_META_BASE + 75
TCP_TUNE_PREV		EQU TCP_OOO_META_BASE + 79
TCP_TUNE_BSS_SIZE	EQU 83
	ASSERT TCP_OOO_META_BASE + TCP_TUNE_BSS_SIZE <= 0x8C00

; Each app lays out its own scratch starting at this base.
; Apps never share BSS (different EXEs, different sessions).
APP_BSS_BASE		EQU 0xB000

; rtl_detect.asm: destructive packet-RAM family probe scratch.  The detector
; is linked only by diagnostics/configuration apps, so it may use app-private
; RAM, but the address still belongs in the common map rather than in the
; library source.
RTLDET_BSS_BASE		EQU APP_BSS_BASE + 600
RTLDET_BSS_SIZE		EQU 45
	ASSERT RTLDET_BSS_BASE + RTLDET_BSS_SIZE <= 0xC000

; ----- Runtime stack top ---------------------------------

; Stack top for large-variant utilities (image at 0x4200), used
; by the CLAIM_RUNTIME_PAGE macro.  It is deliberately inside
; WIN2 rather than WIN1: a stack in WIN1 does not survive a DSS
; console print that scrolls, because BIOS WIN_MOVE maps the
; video page over WIN1 and restores SLOT1 from a POP taken while
; that page is still mapped.  The page under it is the private
; one claimed by WIN2PAGE.CLAIM, so every app BSS map must stay
; clear of the space below this address.
RT_STACK_TOP		EQU 0xBFF0

	ENDIF
