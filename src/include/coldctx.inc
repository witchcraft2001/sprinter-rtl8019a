; ======================================================
; coldctx.inc -- the contract between UNETRTL.DLL's resident resolver
; loop (src/dll/unetrtl.asm, RUN_JOB) and its WIN0 cold overlay
; (src/dll/unetrtl_cold.asm, JOB_STEP).  The two images are assembled
; and relocated independently, so the cold blob never uses an absolute
; address of the main DLL image: it reaches the resident data only
; through the pointers in COLD_CTX (a static, relocated DW table in the
; DLL image, passed as IX) and the job block those pointers name.
; Literal offsets only, never a computed difference of two addresses
; (this project's relocation rule -- see AGENTS.md).
;
; Division of labour.  The cold page holds the whole resolver: literal
; IPv4 parse, next-hop choice, ARP and DNS retries, DNS reply parsing
; and the PING echo.  It is a state machine: every call handles one
; event and answers with one action.  The resident loop keeps what the
; cold page cannot do with DSS/BIOS unreachable and the RST vectors
; gone: environment reads (NETENV.GET_IP), the 1 ms tick and the
; cancel-key poll (TICK_AND_CHECK_KEY), and RING_HAS_PACKET.
;
; RING_HAS_PACKET is deliberately NOT reachable from cold code: on a
; truly empty ring with ISR.OVW latched it calls RECOVER_OVERFLOW,
; which does ISA_CLOSE (EI if the caller had interrupts enabled) /
; DELAY / ISA_OPEN.  If that EI fired while WIN0COLD.RUN still has
; PAGE0 mapped to the cold blob, an interrupt would vector into cold
; bytes instead of the real Z80 interrupt entry.  The resident loop
; calls RING_HAS_PACKET itself and raises EV_FRAME only once a frame is
; confirmed present; the cold side then reads exactly that one frame
; through the hot READ_PACKET.
; ======================================================

	IFNDEF	_COLDCTX_INC
	DEFINE	_COLDCTX_INC

; ---- COLD_CTX: pointers into the resident image (DW each) ----
CCTX_TX_BUF		EQU 0		; &MAIN.TX_BUF; RX_HDR = +60, RX_BUF = +64
CCTX_OUR_IP		EQU 2		; &MAIN.OUR_IP; OUR_MAC = +4
CCTX_READ_PACKET	EQU 4		; &RTL.READ_PACKET
CCTX_ANSWER_REQUEST	EQU 6		; &ARP.ANSWER_REQUEST
CCTX_JOB		EQU 8		; &job block (below)
CCTX_SIZE		EQU 10

; Mirrors MODULE MAIN's RX_BUF_SIZE in unetrtl.asm (the cold blob is a
; separate assembly and cannot see that EQU).
RX_BUF_SIZE_LIT		EQU 1514

; ---- job block (resident BSS; the cold side mirrors it per call) ----
JB_TIMEOUT		EQU 0		; 2: ticks left in the current wait
JB_IP			EQU 2		; 4: out: resolved address
JB_MAC			EQU 6		; 6: out: next-hop MAC (ROUTE, PING)
JB_DNS			EQU 12		; 4: in: NET_DNS1
JB_MASK			EQU 16		; 4: in: NET_MASK
JB_GW			EQU 20		; 4: in: NET_GW
JB_FLAGS		EQU 24		; 1: in: bit2 DNS1, bit1 MASK, bit0 GW present
JB_PING			EQU 25		; 2: in: PING timeout (ms); out: RTT (ticks)
JB_SIZE			EQU 27

; ---- events (B on entry to the cold step) ----
JOB_RESOLVE		EQU 0		; start: name -> JB_IP
JOB_ROUTE		EQU 1		; start: name -> JB_IP + JB_MAC
JOB_PING		EQU 2		; start: ROUTE, then one ICMP echo
EV_FRAME		EQU 3		; a frame is waiting in the NIC ring
EV_TIMEOUT		EQU 4		; JB_TIMEOUT ran out
EV_SENDFAIL		EQU 5		; RTL.SEND_FRAME refused the requested frame

; ---- cold step results ----
; CF=1: failed, A = JOB_FAIL code below.
; CF=0, A=0: done.
; CF=0, A<>0: keep waiting; when BC<>0 first send BC bytes from TX_BUF
;             (the cold step has already armed JB_TIMEOUT for that wait).
FAIL_USAGE		EQU 1		; empty or invalid name
FAIL_NO_DNS		EQU 2		; NET_DNS1 not set
FAIL_NO_GW		EQU 3		; off-subnet and NET_GW not set
FAIL_ARP		EQU 4		; ARP timeout, or a frame could not be sent
FAIL_DNS_TIMEOUT	EQU 5
FAIL_DNS_REPLY		EQU 6		; malformed reply / RCODE
FAIL_CANCEL		EQU 7		; set by the resident loop
FAIL_PING_TIMEOUT	EQU 8
FAIL_PING_SEND		EQU 9

	ENDIF
