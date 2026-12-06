; ======================================================
; unetrtl_cold.asm -- UNETRTL.DLL's resolver and PING, assembled
; SEPARATELY from unetrtl.asm and appended as a trailing blob on the
; DLL's own file (see src/lib/win0cold.asm for the loader and the
; WIN0COLD.RUN dispatcher).  This image is ORG 0x0000 and runs only
; while RUN has mapped its page into MMU window 0: interrupts are off
; for the whole call and BOTH RST vectors, DSS (0x10) and BIOS (0x08),
; are UNREACHABLE.  RUN puts the stack at the top of this page.
;
; The resolver is a state machine (see src/include/coldctx.inc for the
; contract).  Each call handles one event from the resident loop
; (start, frame waiting, timeout, send failure) and answers with one
; action (send this frame and wait, keep waiting, done, failed).  The
; resident loop does what this page cannot: environment reads, the
; 1 ms tick with the cancel-key poll, and RING_HAS_PACKET.
;
; This page reaches the resident image only through the COLD_CTX
; pointers and the job block they name.  Its own variables sit right
; after the code (EQUs below COLD_END); the page stays allocated to
; the DLL for its whole lifetime, so they persist between calls.
;
; Behaviour mirrors the EXE resolver (src/lib/resolve_lib.asm) and
; src/lib/icmp_lib.asm: 3 ARP tries of 3000 ticks, 3 DNS tries of 3000
; ticks with the same XID and a rebuilt query, every discarded frame
; charged one tick, and the same JOB_FAIL reasons.
;
; License: BSD 3-Clause
; ======================================================

	INCLUDE "coldctx.inc"

	DEFINE	LIB_NO_CONSOLE
	DEFINE	UTIL_NO_DELAY_MS
	DEFINE	USE_UTIL_PARSE_DEC_BYTE
	DEFINE	USE_DNS

	ORG 0x0000

	JP	JOB_STEP		; RUN calls 0x0000; A (function code) unused

ARP_RETRIES	EQU 3
ARP_TIMEOUT	EQU 3000
DNS_RETRIES	EQU 3
DNS_TIMEOUT	EQU 3000
PING_PAYLOAD	EQU 32			; fixed by the UNET PING contract
NAME_MAX	EQU 128			; MAX_HOST_LEN in unetrtl.asm

; Phases
PH_ARP_DNS	EQU 0			; ARP for the DNS server's next hop
PH_DNS		EQU 1			; waiting for the DNS reply
PH_ARP_TGT	EQU 2			; ARP for the target's next hop
PH_PING		EQU 3			; waiting for the echo reply

; ------------------------------------------------------
; JOB_STEP: one event.
;   In:  IX = &COLD_CTX, B = event (JOB_* start, EV_*).
;   Out: see coldctx.inc ("cold step results").
; The job block is mirrored into this page on entry and written back on
; exit, so the whole step works on fixed local addresses.
; ------------------------------------------------------
JOB_STEP
	PUSH	BC
	PUSH	IX
	POP	HL
	LD	DE,CTX
	LD	BC,CCTX_SIZE
	LDIR
	LD	HL,(CTX+CCTX_JOB)
	LD	DE,JB
	LD	BC,JB_SIZE
	LDIR
	POP	BC
	CALL	STEP
	PUSH	AF
	PUSH	BC
	LD	HL,JB
	LD	DE,(CTX+CCTX_JOB)
	LD	BC,JB_SIZE
	LDIR
	POP	BC
	POP	AF
	RET

STEP
	LD	A,B
	CP	EV_FRAME
	JR	C,START
	JP	Z,FRAME
	CP	EV_TIMEOUT
	JP	Z,TIMEOUT
	; EV_SENDFAIL: the NIC refused the frame just requested.
	LD	A,(PHASE)
	CP	PH_PING
	LD	A,FAIL_PING_SEND
	SCF
	RET	Z
	LD	A,FAIL_ARP
	RET

; ------------------------------------------------------
; START (A = JOB_RESOLVE / JOB_ROUTE / JOB_PING).  The resident loop
; staged the caller's name at TX_BUF: a name in the caller's WIN0 is
; not readable from here, because this page is what WIN0 shows now.
; ------------------------------------------------------
START
	LD	(KIND),A
	LD	HL,(CTX+CCTX_TX_BUF)
	LD	DE,NAME
	LD	BC,NAME_MAX + 1
	LDIR
	XOR	A
	LD	(DE),A			; NAME_MAX + 2 bytes: always terminated
	LD	HL,NAME
	LD	DE,JB+JB_IP
	CALL	PARSE_IPV4
	JR	NC,RESOLVED
	LD	A,(NAME)
	OR	A
	LD	A,FAIL_USAGE
	SCF
	RET	Z
	LD	A,(JB+JB_FLAGS)
	AND	4
	LD	A,FAIL_NO_DNS
	SCF
	RET	Z
	LD	HL,JB+JB_DNS
	LD	A,PH_ARP_DNS
	JR	ARP_PHASE

; The name is resolved (JB_IP).  RESOLVE is done; ROUTE and PING go on
; to the target's next hop.
RESOLVED
	LD	A,(KIND)
	OR	A			; JOB_RESOLVE; CF=0
	RET	Z
	LD	HL,JB+JB_IP
	LD	A,PH_ARP_TGT
	; fall through

; ARP_PHASE: HL = address to reach, A = PH_ARP_DNS / PH_ARP_TGT.
ARP_PHASE
	LD	(PHASE),A
	CALL	NEXT_HOP
	LD	A,FAIL_NO_GW
	RET	C
	LD	A,ARP_RETRIES
	LD	(RETRIES),A
SEND_ARP
	CALL	BUILD_ARP
	LD	BC,60
	LD	HL,ARP_TIMEOUT
	; fall through

; SEND_WAIT: ask the resident loop to send BC bytes from TX_BUF and
; wait up to HL ticks.
SEND_WAIT
	LD	(JB+JB_TIMEOUT),HL
	LD	A,1
	OR	A			; NZ, CF=0
	RET

; ------------------------------------------------------
; TIMEOUT: the current wait ran out (or a discarded frame used up its
; last tick).
; ------------------------------------------------------
TIMEOUT
	LD	A,(PHASE)
	CP	PH_PING
	LD	A,FAIL_PING_TIMEOUT
	SCF
	RET	Z
	LD	HL,RETRIES
	DEC	(HL)
	JR	Z,.give_up
	LD	A,(PHASE)
	CP	PH_DNS
	JR	Z,SEND_DNS
	JR	SEND_ARP
.give_up
	LD	A,(PHASE)
	CP	PH_DNS
	LD	A,FAIL_DNS_TIMEOUT
	SCF
	RET	Z
	LD	A,FAIL_ARP
	RET

; ------------------------------------------------------
; START_DNS: the DNS server's next hop answered ARP.
; ------------------------------------------------------
START_DNS
	LD	A,PH_DNS
	LD	(PHASE),A
	; XID: two samples of R around a little work; nothing here repeats
	; between calls exactly, and the reply filter only needs a match.
	LD	A,R
	LD	(XID),A
	LD	HL,(JB+JB_TIMEOUT)
	LD	A,R
	XOR	L
	XOR	H
	LD	(XID+1),A
	LD	A,DNS_RETRIES
	LD	(RETRIES),A
SEND_DNS
	; Rebuilt for every attempt: frames received meanwhile may overwrite
	; the shared TX tail.  The XID stays, so a late reply still matches.
	CALL	BUILD_DNS		; -> BC = frame length
	LD	A,FAIL_USAGE
	RET	C
	LD	HL,DNS_TIMEOUT
	JR	SEND_WAIT

; ------------------------------------------------------
; START_PING: the target's next hop is known.
; ------------------------------------------------------
START_PING
	LD	A,PH_PING
	LD	(PHASE),A
	LD	HL,(SEQ)
	INC	HL
	LD	(SEQ),HL
	CALL	BUILD_ECHO		; -> BC = frame length
	LD	HL,(JB+JB_PING)
	LD	(PING_START),HL
	JR	SEND_WAIT

; ------------------------------------------------------
; FRAME: read the one frame the resident loop saw in the ring.
; ------------------------------------------------------
FRAME
	LD	HL,(CTX+CCTX_TX_BUF)
	LD	DE,60
	ADD	HL,DE			; RX_HDR
	LD	E,L
	LD	D,H
	INC	DE
	INC	DE
	INC	DE
	INC	DE			; RX_BUF
	LD	(RXBUF),DE
	LD	BC,RX_BUF_SIZE_LIT
	LD	IY,(CTX+CCTX_READ_PACKET)
	CALL	JP_IY
	JP	C,MISS
	LD	IX,(RXBUF)
	LD	A,(PHASE)
	CP	PH_DNS
	JP	Z,FRAME_DNS
	CP	PH_PING
	JP	Z,FRAME_PING
	; ARP reply from the next hop?
	LD	A,(IX+12)
	CP	0x08
	JP	NZ,MISS
	LD	A,(IX+13)
	CP	0x06
	JP	NZ,MISS
	LD	A,(IX+14+6)
	OR	A
	JP	NZ,MISS
	LD	A,(IX+14+7)
	CP	2			; reply
	JP	NZ,MISS
	LD	DE,14+14		; sender IP
	LD	HL,NH_IP
	CALL	MATCH4
	JP	NZ,MISS
	LD	HL,(RXBUF)
	LD	DE,14+8			; sender MAC
	ADD	HL,DE
	LD	DE,NH_MAC
	LD	BC,6
	LDIR
	LD	A,(PHASE)
	CP	PH_ARP_DNS
	JP	Z,START_DNS
	LD	HL,NH_MAC
	LD	DE,JB+JB_MAC
	LD	BC,6
	LDIR
	LD	A,(KIND)
	CP	JOB_PING
	JP	Z,START_PING
	XOR	A			; ROUTE done
	RET

; Not the awaited frame: charge one tick, so a flood of other traffic
; cannot stretch the tick-counted timeout.
MISS
	LD	HL,(JB+JB_TIMEOUT)
	DEC	HL
	LD	(JB+JB_TIMEOUT),HL
	LD	A,H
	OR	L
	JP	Z,TIMEOUT
	LD	BC,0			; nothing to send; A<>0, CF=0
	RET

FRAME_DNS
	LD	A,(IX+12)
	CP	0x08
	JP	NZ,MISS
	LD	A,(IX+13)
	OR	A
	JP	NZ,MISS
	LD	A,(IX+14)
	CP	0x45
	JP	NZ,MISS
	LD	A,(IX+14+9)
	CP	17			; UDP
	JP	NZ,MISS
	LD	DE,14+12		; source IP
	LD	HL,JB+JB_DNS
	CALL	MATCH4
	JP	NZ,MISS
	LD	A,(IX+34)
	OR	A
	JP	NZ,MISS
	LD	A,(IX+35)
	CP	53			; from port 53
	JP	NZ,MISS
	LD	A,(IX+36)
	CP	0xC2			; to our fixed port 0xC200
	JP	NZ,MISS
	LD	A,(IX+37)
	OR	A
	JP	NZ,MISS
	LD	H,(IX+38)
	LD	L,(IX+39)
	LD	BC,8
	OR	A
	SBC	HL,BC			; DNS message length
	JP	C,MISS
	LD	B,H
	LD	C,L
	LD	HL,(RXBUF)
	LD	DE,42
	ADD	HL,DE
	LD	IY,(XID)		; IY = XID hi:lo
	LD	DE,JB+JB_IP
	CALL	DNS.PARSE_REPLY
	LD	A,FAIL_DNS_REPLY
	RET	C
	JP	RESOLVED

FRAME_PING
	; Routers ARP for the sender before they return a reply.
	LD	IY,(CTX+CCTX_ANSWER_REQUEST)
	CALL	JP_IY
	JP	NC,MISS			; it was an ARP request for us
	LD	IX,(RXBUF)
	LD	A,(IX+12)
	CP	0x08
	JP	NZ,MISS
	LD	A,(IX+13)
	OR	A
	JP	NZ,MISS
	LD	A,(IX+14)
	CP	0x45
	JP	NZ,MISS
	LD	A,(IX+14+9)
	CP	1			; ICMP
	JP	NZ,MISS
	LD	DE,14+12		; source IP
	LD	HL,JB+JB_IP
	CALL	MATCH4
	JP	NZ,MISS
	LD	A,(IX+34)
	OR	A			; echo reply
	JP	NZ,MISS
	LD	A,(IX+38)
	CP	'R'
	JP	NZ,MISS
	LD	A,(IX+39)
	CP	'T'
	JP	NZ,MISS
	LD	HL,(SEQ)
	LD	A,(IX+40)
	CP	H
	JP	NZ,MISS
	LD	A,(IX+41)
	CP	L
	JP	NZ,MISS
	; RTT = ticks consumed: one per 1 ms tick or discarded frame.
	LD	HL,(PING_START)
	LD	DE,(JB+JB_TIMEOUT)
	OR	A
	SBC	HL,DE
	LD	(JB+JB_PING),HL
	XOR	A
	RET

; MATCH4: Z if the 4 bytes at RXBUF+DE equal the 4 bytes at HL.
; Trashes A, B, DE, HL.
MATCH4
	PUSH	HL
	LD	HL,(RXBUF)
	ADD	HL,DE
	POP	DE
	LD	B,4
.lp
	LD	A,(DE)
	CP	(HL)
	RET	NZ
	INC	HL
	INC	DE
	DJNZ	.lp
	RET

JP_IY
	JP	(IY)

; ------------------------------------------------------
; NEXT_HOP: HL = 4-byte destination -> NH_IP (the destination itself
; when it is on our subnet or NET_MASK is unset, else NET_GW).
;   Out: CF=1 off-subnet and NET_GW unset.
; ------------------------------------------------------
NEXT_HOP
	LD	DE,NH_IP
	LD	BC,4
	LDIR
	LD	A,(JB+JB_FLAGS)
	AND	2			; NET_MASK set?  (AND clears CF)
	RET	Z
	LD	HL,NH_IP
	LD	DE,(CTX+CCTX_OUR_IP)
	LD	IX,JB+JB_MASK
	LD	B,4
.lp
	LD	A,(IX+0)
	AND	(HL)
	LD	C,A
	LD	A,(DE)
	AND	(IX+0)
	CP	C
	JR	NZ,.off
	INC	HL
	INC	DE
	INC	IX
	DJNZ	.lp
	RET				; equal: CF=0
.off
	LD	A,(JB+JB_FLAGS)
	RRCA				; CF = NET_GW set
	CCF
	RET	C
	LD	HL,JB+JB_GW
	LD	DE,NH_IP
	LD	BC,4
	LDIR
	RET				; CF=0

; ------------------------------------------------------
; BUILD_ARP: 60-byte broadcast "who-has NH_IP" at TX_BUF.
; ------------------------------------------------------
BUILD_ARP
	LD	DE,(CTX+CCTX_TX_BUF)
	LD	A,0xFF
	LD	B,6
.dst
	LD	(DE),A
	INC	DE
	DJNZ	.dst
	CALL	PUT_OUR_MAC
	LD	HL,ARP_HEAD
	LD	BC,10
	LDIR
	CALL	PUT_OUR_MAC		; sender MAC
	CALL	PUT_OUR_IP		; sender IP
	XOR	A
	LD	B,6
.tmac
	LD	(DE),A
	INC	DE
	DJNZ	.tmac
	LD	HL,NH_IP
	LD	BC,4
	LDIR
	XOR	A
	LD	B,18			; pad 42 -> 60
.pad
	LD	(DE),A
	INC	DE
	DJNZ	.pad
	RET
ARP_HEAD	DB 0x08,0x06, 0x00,0x01, 0x08,0x00, 6, 4, 0x00,0x01

PUT_OUR_MAC
	LD	HL,(CTX+CCTX_OUR_IP)
	LD	BC,4
	ADD	HL,BC
	LD	C,6
	LDIR
	RET
PUT_OUR_IP
	LD	HL,(CTX+CCTX_OUR_IP)
	LD	BC,4
	LDIR
	RET

; ------------------------------------------------------
; BUILD_IP: Ethernet + IPv4 header at TX_BUF, IP checksum included.
;   In:  HL = destination MAC, IX = destination IP, A = protocol,
;        BC = IP total length.
;   Out: DE = TX_BUF + 34.
; ------------------------------------------------------
BUILD_IP
	LD	(IP_PROTO),A
	LD	(IP_LEN),BC
	LD	DE,(CTX+CCTX_TX_BUF)
	LD	BC,6
	LDIR
	CALL	PUT_OUR_MAC
	EX	DE,HL
	LD	(HL),0x08		; IPv4
	INC	HL
	LD	(HL),0x00
	INC	HL
	LD	(HL),0x45
	INC	HL
	LD	(HL),0
	INC	HL
	LD	A,(IP_LEN+1)
	LD	(HL),A
	INC	HL
	LD	A,(IP_LEN)
	LD	(HL),A
	INC	HL
	LD	(HL),0			; identification 1
	INC	HL
	LD	(HL),1
	INC	HL
	LD	(HL),0			; flags / fragment offset
	INC	HL
	LD	(HL),0
	INC	HL
	LD	(HL),64			; TTL
	INC	HL
	LD	A,(IP_PROTO)
	LD	(HL),A
	INC	HL
	LD	(HL),0			; checksum placeholder
	INC	HL
	LD	(HL),0
	INC	HL
	EX	DE,HL
	CALL	PUT_OUR_IP
	PUSH	IX
	POP	HL
	LD	BC,4
	LDIR
	PUSH	DE
	LD	IX,(CTX+CCTX_TX_BUF)
	LD	BC,14
	ADD	IX,BC
	PUSH	IX
	LD	C,20
	CALL	UTIL.CHECKSUM		; HL = checksum; trashes IX
	POP	IX
	LD	(IX+10),H
	LD	(IX+11),L
	POP	DE
	RET

; ------------------------------------------------------
; BUILD_DNS: ETH+IP+UDP+DNS query for NAME at TX_BUF.
;   Out: CF=0, BC = frame length; CF=1 invalid name.
; ------------------------------------------------------
BUILD_DNS
	LD	HL,(CTX+CCTX_TX_BUF)
	LD	DE,42
	ADD	HL,DE
	EX	DE,HL			; DE = DNS message
	PUSH	DE
	LD	BC,(XID)		; B = hi, C = lo
	LD	HL,NAME
	CALL	DNS.BUILD_QUERY		; DE = past the message
	POP	HL
	RET	C
	EX	DE,HL
	OR	A
	SBC	HL,DE			; message length
	LD	BC,8
	ADD	HL,BC
	LD	(UDP_LEN),HL
	LD	C,20
	ADD	HL,BC
	LD	B,H
	LD	C,L			; IP total length
	PUSH	BC
	LD	HL,NH_MAC
	LD	IX,JB+JB_DNS
	LD	A,17
	CALL	BUILD_IP
	EX	DE,HL
	LD	(HL),0xC2		; source port 0xC200
	INC	HL
	LD	(HL),0x00
	INC	HL
	LD	(HL),0			; destination port 53
	INC	HL
	LD	(HL),53
	INC	HL
	LD	A,(UDP_LEN+1)
	LD	(HL),A
	INC	HL
	LD	A,(UDP_LEN)
	LD	(HL),A
	INC	HL
	LD	(HL),0			; no UDP checksum
	INC	HL
	LD	(HL),0
	POP	HL
	LD	BC,14
	ADD	HL,BC
	LD	B,H
	LD	C,L
	OR	A
	RET

; ------------------------------------------------------
; BUILD_ECHO: ETH+IP+ICMP echo request to JB_IP via JB_MAC.
;   Out: BC = frame length.
; ------------------------------------------------------
BUILD_ECHO
	LD	HL,JB+JB_MAC
	LD	IX,JB+JB_IP
	LD	A,1			; ICMP
	LD	BC,20 + 8 + PING_PAYLOAD
	CALL	BUILD_IP
	PUSH	DE
	EX	DE,HL
	LD	(HL),8			; echo request
	INC	HL
	LD	(HL),0
	INC	HL
	LD	(HL),0			; checksum placeholder
	INC	HL
	LD	(HL),0
	INC	HL
	LD	(HL),'R'		; identifier
	INC	HL
	LD	(HL),'T'
	INC	HL
	LD	A,(SEQ+1)		; sequence, big-endian
	LD	(HL),A
	INC	HL
	LD	A,(SEQ)
	LD	(HL),A
	INC	HL
	XOR	A
	LD	B,PING_PAYLOAD
.pay
	LD	(HL),A
	INC	HL
	INC	A
	DJNZ	.pay
	POP	IX
	PUSH	IX
	LD	BC,8 + PING_PAYLOAD
	CALL	UTIL.CHECKSUM
	POP	IX
	LD	(IX+2),H
	LD	(IX+3),L
	LD	BC,14 + 20 + 8 + PING_PAYLOAD
	RET

; ------------------------------------------------------
; PARSE_IPV4: dotted quad at HL -> 4 bytes at DE, the same rules as
; cmdline_lib.asm's PARSE_IPV4.  Out: CF=1 not a literal address.
; ------------------------------------------------------
PARSE_IPV4
	LD	B,4
.lp
	CALL	UTIL.PARSE_DEC_BYTE	; preserves BC
	RET	C
	LD	(DE),A
	INC	DE
	DEC	B
	JR	Z,.end
	LD	A,(HL)
	CP	'.'
	SCF
	RET	NZ
	INC	HL
	JR	.lp
.end
	LD	A,(HL)
	OR	A			; trailing junk?
	RET	Z
	SCF
	RET

SEQ		DW 0			; ICMP sequence, persists between PINGs

; dns_lib (BUILD_QUERY / PARSE_REPLY) and util (CHECKSUM /
; PARSE_DEC_BYTE): pure register/buffer code, no RST, no fixed address.
	INCLUDE "dns_lib.asm"
	INCLUDE "util.asm"

COLD_END
; ---- page-local variables, after the loaded bytes ----
CTX		EQU COLD_END			; CCTX_SIZE
JB		EQU CTX + CCTX_SIZE		; JB_SIZE
NAME		EQU JB + JB_SIZE		; NAME_MAX + 2
KIND		EQU NAME + NAME_MAX + 2		; 1
PHASE		EQU KIND + 1			; 1
RETRIES		EQU PHASE + 1			; 1
XID		EQU RETRIES + 1			; 2: lo, hi
RXBUF		EQU XID + 2			; 2
NH_IP		EQU RXBUF + 2			; 4
NH_MAC		EQU NH_IP + 4			; 6
UDP_LEN		EQU NH_MAC + 6			; 2
PING_START	EQU UDP_LEN + 2			; 2
IP_PROTO	EQU PING_START + 2		; 1
IP_LEN		EQU IP_PROTO + 1		; 2
COLD_VARS_END	EQU IP_LEN + 2
	; RUN starts the stack at 0x4000; keep 1 KB for it (the hot
	; READ_PACKET / ANSWER_REQUEST -> SEND_FRAME paths run on it too).
	ASSERT	COLD_VARS_END <= 0x3C00
