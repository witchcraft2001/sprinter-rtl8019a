; ======================================================
; tcp_bulk.asm -- sliding-window bulk sender for one TCP stream.
; Included inside MODULE TCP by tcp_lib.asm when USE_TCP_BULK_SEND
; is defined (stand-alone EXE builds only, never the UNET DLL).
;
; Why: the stop-and-wait SEND keeps one segment in flight.  A receiver
; delays the ACK of a lone segment (40 ms on Linux, up to 200 ms on
; Windows), so a 536-byte stop-and-wait upload measured ~10 KiB/s no
; matter how fast the card is.  BULK_SEND keeps several full-sized
; segments in flight, which makes the receiver acknowledge every second
; segment at once, and retransmits whatever the peer did not confirm.
;
; Model (all offsets are 16-bit stream offsets, modulo 65536; every live
; difference is below the ring size, so 16-bit arithmetic is exact):
;
;     UNA <= NXT <= FILL <= UNA + ring size
;     [UNA, FILL)  bytes in the caller's ring; nothing is overwritten
;                  until the peer has acknowledged it, so every
;                  retransmission is rebuilt from the ring itself.
;     MAX          highest offset ever sent (NXT is rewound on loss).
;     END          FILL plus the FIN octet once the producer hit EOF.
;
; Loss recovery is go-back-N from UNA, entered by an RTO (500 ms,
; doubling to 4 s, six attempts without progress before giving up) or by
; three duplicate ACKs.  Until the ACK passes the pre-loss high mark the
; flight is capped at two segments, so a receiver that keeps out-of-order
; data answers with one cumulative ACK instead of seeing the whole window
; again.  A zero window is probed after each RTO with an empty segment at
; SND.UNA-1 (as Linux does): it draws an ACK with the current window but
; consumes no data, so the stream has no hole when the window reopens.
; The same six-attempt budget bounds a window that never reopens.  A
; transmit failure counts as a lost frame; the RTO resends it.
;
; Segment size is the peer's SYN-ACK MSS (536 when absent, at most 1460).
; Payload is not copied: the 54-byte header is built in TX_BUF and the
; payload streams from the ring through RTL.SEND_FRAME_SG, so TX_BUF
; stays TCP_MAX_FRAME bytes.
;
; Caller contract (labels in MODULE MAIN):
;   BULK_RING       ring base address
;   BULK_RING_SIZE  power of two, at least 256
;   BULK_CHUNK      producer read size; BULK_RING_SIZE - BULK_CHUNK
;                   bytes may be in flight, which must cover one MSS
;   BULK_FILL       producer.  In: HL = destination, DE = byte count
;                   (1..BULK_CHUNK), ISA window open.  Out: window open,
;                   DE = bytes stored (0 = end of stream); or CF=1 to
;                   abort the transfer, A = value for TCP_LAST_FAIL.
;                   It runs with the window open and may close it for
;                   DSS work (file read, key poll, progress) -- it is
;                   the transfer's regular breathing point.
;
; BULK_SEND
;   In:  A = 1 to end the stream with FIN, 0 to leave it open.
;        TCP state ESTAB, ISA window open.
;   Out: CF=0 every byte (and the FIN) acknowledged; with FIN the
;        peer's own FIN is ACKed too (waited for up to BULK_FIN_WAIT),
;        the session is ST_CLOSED and TCP.CLOSE is a no-op.
;        CF=1 TCP_LAST_FAIL = F_TIMEOUT (no progress), F_RST, F_CANCEL,
;        F_BAD_SEG (peer FIN before the end), or the producer's code.
;        SND_UNA = SND_NXT = first unacknowledged octet either way.
;
; Peer MSS and window come from the SYN-ACK of the most recent TCP.OPEN
; (BULK_NOTE_SYNACK); call BULK_SEND on that connection.  They live
; outside the swapped TCP context: FTP opens its data connection last.
;
; License: BSD 3-Clause
; ======================================================

BULK_RTO_INIT	EQU 500		; ms; above any delayed-ACK timer
BULK_RTO_MAX	EQU 4000
BULK_TRIES	EQU 6		; RTOs without progress before F_TIMEOUT
BULK_DUPACK	EQU 3
BULK_FIN_WAIT	EQU 1000		; ms for the peer's FIN after ours is ACKed
BULK_MIN_SEG	EQU 256		; smallest window-limited segment worth sending
BULK_MSS_MAX	EQU 1460
BULK_MSS_MIN	EQU 64
BULK_FLIGHT	EQU @MAIN.BULK_RING_SIZE - @MAIN.BULK_CHUNK
BULK_MASK_HI	EQU HIGH (@MAIN.BULK_RING_SIZE - 1)
BULK_RX_TCP	EQU @MAIN.RX_BUF + 14 + IP_HDR_LEN
BULK_ZERO_LEN	EQU 14		; TCP_BULK_UNA .. TCP_BULK_EOF


; ------------------------------------------------------
; BULK_NOTE_SYNACK: record the peer's window and MSS option from the
; SYN-ACK in RX_BUF.  Called by OPEN.  Trashes A, BC, DE, HL.
; ------------------------------------------------------
BULK_NOTE_SYNACK
	LD	A,(BULK_RX_TCP + 14)
	LD	H,A
	LD	A,(BULK_RX_TCP + 15)
	LD	L,A
	LD	(TCP_BULK_WIN),HL
	LD	HL,536			; RFC 1122 default without an option
	LD	(TCP_BULK_MSS),HL
	LD	A,(BULK_RX_TCP + 12)
	AND	0xF0
	RRCA
	RRCA				; header length in bytes
	SUB	20
	RET	C
	RET	Z
	LD	B,A			; option bytes left
	LD	HL,BULK_RX_TCP + 20
.OPT
	LD	A,(HL)
	OR	A
	RET	Z			; end of option list
	DEC	A
	JR	NZ,.NOT_NOP
	INC	HL
	DJNZ	.OPT
	RET
.NOT_NOP
	DEC	A			; kind 2 -> 0
	INC	HL
	LD	C,(HL)			; option length
	JR	NZ,.SKIP
	LD	A,B
	CP	4
	RET	C
	INC	HL
	LD	D,(HL)
	INC	HL
	LD	E,(HL)
	EX	DE,HL
	LD	DE,BULK_MSS_MAX
	CALL	BULK_SEND.MIN
	LD	DE,BULK_MSS_MIN
	OR	A
	SBC	HL,DE
	ADD	HL,DE
	RET	C			; nonsense MSS: keep 536
	LD	(TCP_BULK_MSS),HL
	RET
.SKIP
	LD	A,C
	CP	2
	RET	C			; malformed length
	LD	A,B
	SUB	C
	RET	C
	RET	Z
	LD	B,A
	LD	A,C
	DEC	A			; HL sits on the length byte
	ADD	A,L
	LD	L,A
	JR	NC,.OPT
	INC	H
	JR	.OPT


; ------------------------------------------------------
; BULK_SEND: see the header above.
; ------------------------------------------------------
BULK_SEND
	LD	(TCP_BULK_FIN),A
	LD	A,ACK_WAIT_ANY
	LD	(TCP_ACK_WAIT_STATE),A
	LD	HL,TCP_SND_NXT
	LD	DE,TCP_BULK_UNA32
	CALL	COPY_SEQ32
	LD	A,(TCP_SND_NXT + 2)
	LD	H,A
	LD	A,(TCP_SND_NXT + 3)
	LD	L,A
	LD	(TCP_BULK_ISS),HL
	LD	HL,TCP_BULK_UNA
	LD	B,BULK_ZERO_LEN
	XOR	A
.CLR
	LD	(HL),A
	INC	HL
	DJNZ	.CLR
	CALL	.PROGRESS

.LOOP
	; Done before draining: the frame behind the final ACK is usually the
	; peer's FIN or the FTP "226" on the other connection; .DONE handles
	; both instead of feeding them to .ON_ACK.
	CALL	.IS_DONE
	JP	Z,.DONE
	; Acknowledgements next: they free ring space and open the window.
	CALL	@RTL.RING_HAS_PACKET
	LD	HL,1			; drain without waiting
	JP	NZ,.RECEIVE
	; Top up a short tail before sending, so segments stay full-sized.
	CALL	.UNSENT
	LD	DE,(TCP_BULK_MSS)
	OR	A
	SBC	HL,DE
	JR	NC,.SEND
	CALL	.FILL
	JP	C,.FATAL
	JR	NZ,.LOOP

.SEND
	CALL	.UNSENT
	LD	A,H
	OR	L
	JR	Z,.TRY_FIN
	LD	DE,(TCP_BULK_MSS)
	CALL	.MIN
	PUSH	HL
	CALL	.RING_POS
	EX	DE,HL
	LD	HL,@MAIN.BULK_RING_SIZE
	OR	A
	SBC	HL,DE			; bytes to the ring's end
	POP	DE
	CALL	.MIN
	LD	(TCP_BULK_LEN),HL	; wanted length
	CALL	.ROOM
	LD	DE,(TCP_BULK_LEN)
	CALL	.MIN
	LD	A,H
	OR	L
	JR	Z,.NO_SEND
	LD	DE,(TCP_BULK_LEN)
	LD	(TCP_BULK_LEN),HL
	OR	A
	SBC	HL,DE
	JR	Z,.XMIT			; not cut by the window
	CALL	.FLIGHT
	LD	A,H
	OR	L
	JR	Z,.XMIT
	LD	HL,(TCP_BULK_LEN)
	LD	DE,BULK_MIN_SEG
	OR	A
	SBC	HL,DE
	JR	C,.NO_SEND		; wait for more window instead of a sliver
.XMIT
	CALL	.SET_SEQ
	CALL	.RING_POS
	LD	DE,@MAIN.BULK_RING
	ADD	HL,DE
	LD	(SEND.SAVE_DATA),HL
	LD	HL,(TCP_BULK_LEN)
	LD	(SEND.SAVE_LEN),HL
	CALL	BUILD_DATA
	CALL	XMIT_DATA		; CF ignored: a lost frame, the RTO resends
	LD	HL,(TCP_BULK_LEN)
.ADVANCE
	LD	DE,(TCP_BULK_NXT)
	ADD	HL,DE
	LD	(TCP_BULK_NXT),HL
	LD	DE,(TCP_BULK_MAX)
	OR	A
	SBC	HL,DE
	BIT	7,H
	JR	NZ,.KEEP_MAX
	ADD	HL,DE
	LD	(TCP_BULK_MAX),HL
.KEEP_MAX
	JP	.LOOP

.TRY_FIN
	LD	A,(TCP_BULK_EOF)
	LD	B,A
	LD	A,(TCP_BULK_FIN)
	AND	B
	JR	Z,.NO_SEND
	LD	HL,(TCP_BULK_END)
	LD	DE,(TCP_BULK_NXT)
	OR	A
	SBC	HL,DE
	JR	Z,.NO_SEND		; FIN already in flight
	CALL	.SET_SEQ
	CALL	BUILD_FIN
	CALL	XMIT_TX_BUF
	LD	HL,1			; FIN occupies one sequence number
	JR	.ADVANCE

.NO_SEND
	; Window full: read ahead while the ACKs are on their way.
	CALL	.FILL
	JP	C,.FATAL
	JP	NZ,.LOOP
	LD	HL,(TCP_BULK_RTO_LEFT)
	LD	A,H
	OR	L
	JR	Z,.EXPIRED
.RECEIVE
	LD	(TCP_BULK_QUANTUM),HL
	LD	(RECV_TIMEOUT),HL
	CALL	RECV
	PUSH	AF
	; Charge the time RECV spent, at least one tick, to the RTO.
	LD	HL,(TCP_BULK_QUANTUM)
	LD	DE,(TCP_TIMEOUT_LEFT)
	OR	A
	SBC	HL,DE
	JR	NZ,.CHARGE
	INC	HL
.CHARGE
	EX	DE,HL
	LD	HL,(TCP_BULK_RTO_LEFT)
	OR	A
	SBC	HL,DE
	JR	NC,.CHARGED
	LD	HL,0
.CHARGED
	LD	(TCP_BULK_RTO_LEFT),HL
	POP	AF
	JR	NC,.SEGMENT
	LD	A,(TCP_STATE)
	CP	ST_CLOSE_WAIT
	JR	Z,.PEER_FIN
	LD	A,(TCP_LAST_FAIL)
	CP	F_TIMEOUT
	JP	NZ,.FATAL		; RST, cancel, ACK transmit failure
	JP	.LOOP
.SEGMENT
	CALL	.ON_ACK
	JP	.LOOP
.PEER_FIN
	; The FIN+ACK that answers ours is the normal end of an upload.
	CALL	.ON_ACK
	CALL	.IS_DONE
	JR	Z,.DONE
	LD	A,F_BAD_SEG
	LD	(TCP_LAST_FAIL),A
	JR	.FATAL

.EXPIRED
	LD	HL,TCP_BULK_RETRY
	DEC	(HL)
	JR	NZ,.BACKOFF
	LD	A,F_TIMEOUT
	LD	(TCP_LAST_FAIL),A
	JR	.FATAL
.BACKOFF
	LD	HL,(TCP_BULK_RTO)
	ADD	HL,HL
	LD	DE,BULK_RTO_MAX
	CALL	.MIN
	LD	(TCP_BULK_RTO),HL
	LD	(TCP_BULK_RTO_LEFT),HL
	LD	HL,(TCP_BULK_MAX)
	LD	DE,(TCP_BULK_UNA)
	OR	A
	SBC	HL,DE
	JR	Z,.PROBE		; nothing outstanding: the window is shut
	CALL	.GO_BACK
	JP	.LOOP
.PROBE
	; Empty segment at SND.UNA-1: outside the peer's window, so it is
	; answered with an ACK carrying the current window.
	LD	HL,TCP_BULK_UNA32
	LD	DE,TCP_SND_NXT
	CALL	COPY_SEQ32
	EX	DE,HL			; HL = TCP_SND_NXT + 4
	LD	B,4
.SEQ_DEC
	DEC	HL
	DEC	(HL)
	LD	A,(HL)
	INC	A
	JR	NZ,.SEQ_DONE		; no borrow into the next byte
	DJNZ	.SEQ_DEC
.SEQ_DONE
	CALL	BUILD_ACK
	CALL	XMIT_TX_BUF
	JP	.LOOP

.DONE
	CALL	.FINISH
	LD	A,(TCP_BULK_FIN)
	OR	A
	JR	Z,.STAY_OPEN
	; FIN-WAIT-2: our FIN is acknowledged and the peer's own FIN normally
	; follows within milliseconds (its application closes on our end of
	; stream).  Left unacknowledged, the peer resends it for its whole
	; retransmission budget -- a dozen frames from pyftpdlib.  RECV ACKs
	; an in-sequence FIN by itself, so one bounded RECV is the whole
	; handshake; its outcome does not matter, every byte is confirmed.
	; A two-session app must define USE_TCP_SIDE_FRAME, or this wait
	; consumes and drops its other session's frames (FTP's "226").
	LD	A,(TCP_STATE)
	CP	ST_CLOSE_WAIT
	JR	Z,.CLOSED		; FIN+ACK came together, already ACKed
	LD	HL,BULK_FIN_WAIT
	LD	(RECV_TIMEOUT),HL
	CALL	RECV
.CLOSED
	XOR	A
	LD	(TCP_STATE),A		; ST_CLOSED
.STAY_OPEN
	XOR	A			; CF=0
	LD	(TCP_LAST_FAIL),A
	RET
.FATAL
	CALL	.FINISH
	SCF
	RET

.FINISH
	XOR	A
	LD	(TCP_ACK_WAIT_STATE),A
	LD	HL,TCP_BULK_UNA32
	LD	DE,TCP_SND_UNA
	CALL	COPY_SEQ32
	LD	HL,TCP_BULK_UNA32
	LD	DE,TCP_SND_NXT
	JP	COPY_SEQ32

; ZF=1 when the producer is exhausted and the peer acknowledged END.
.IS_DONE
	LD	A,(TCP_BULK_EOF)
	DEC	A
	RET	NZ
	LD	HL,(TCP_BULK_END)
	LD	DE,(TCP_BULK_UNA)
	OR	A
	SBC	HL,DE
	RET

; HL = FILL - NXT, 0 while the FIN is the octet in flight.
.UNSENT
	LD	HL,(TCP_BULK_FILL)
	LD	DE,(TCP_BULK_NXT)
	OR	A
	SBC	HL,DE
	BIT	7,H
	RET	Z
	LD	HL,0
	RET

; HL = NXT - UNA.  Trashes DE.
.FLIGHT
	LD	HL,(TCP_BULK_NXT)
	LD	DE,(TCP_BULK_UNA)
	OR	A
	SBC	HL,DE
	RET

; HL = ring offset of NXT.
.RING_POS
	LD	HL,(TCP_BULK_NXT)
	LD	A,H
	AND	BULK_MASK_HI
	LD	H,A
	RET

; HL = min(HL, DE) unsigned; DE = the other value.
.MIN
	OR	A
	SBC	HL,DE
	ADD	HL,DE
	RET	C
	EX	DE,HL
	RET

; HL = octets the window still admits beyond the flight.
.ROOM
	LD	HL,(TCP_BULK_UNA)
	LD	DE,(TCP_BULK_RECOVER)
	OR	A
	SBC	HL,DE
	LD	DE,BULK_FLIGHT
	BIT	7,H
	JR	Z,.CAP
	LD	HL,(TCP_BULK_MSS)	; recovering: two segments at a time
	ADD	HL,HL
	EX	DE,HL
.CAP
	LD	HL,(TCP_BULK_WIN)
	CALL	.MIN
	LD	B,H
	LD	C,L
	CALL	.FLIGHT
	EX	DE,HL
	LD	H,B
	LD	L,C
	OR	A
	SBC	HL,DE
	RET	NC
	LD	HL,0
	RET

; TCP_SND_NXT = sequence number of NXT; restart the RTO for a new flight.
.SET_SEQ
	LD	HL,TCP_BULK_UNA32
	LD	DE,TCP_SND_NXT
	CALL	COPY_SEQ32
	CALL	.FLIGHT
	LD	B,H
	LD	C,L
	LD	A,H
	OR	L
	JR	NZ,.SEQ_ADD
	LD	HL,(TCP_BULK_RTO)
	LD	(TCP_BULK_RTO_LEFT),HL
.SEQ_ADD
	LD	DE,TCP_SND_NXT
	JP	ADD32_BE_BC

; Producer step.  CF=1 fatal; ZF=0 something was read or EOF was seen;
; ZF=1 nothing to do (EOF already seen, or no chunk of ring space free).
.FILL
	LD	A,(TCP_BULK_EOF)
	OR	A
	JR	NZ,.FILL_NONE
	LD	HL,(TCP_BULK_FILL)
	LD	DE,(TCP_BULK_UNA)
	OR	A
	SBC	HL,DE
	LD	DE,BULK_FLIGHT + 1
	OR	A
	SBC	HL,DE
	JR	NC,.FILL_NONE
	LD	HL,(TCP_BULK_FILL)
	LD	A,H
	AND	BULK_MASK_HI
	LD	H,A
	PUSH	HL
	EX	DE,HL
	LD	HL,@MAIN.BULK_RING_SIZE
	OR	A
	SBC	HL,DE			; never read across the ring's end
	LD	DE,@MAIN.BULK_CHUNK
	CALL	.MIN
	EX	DE,HL
	POP	HL
	LD	BC,@MAIN.BULK_RING
	ADD	HL,BC
	CALL	@MAIN.BULK_FILL
	JR	C,.FILL_FAIL
	LD	A,D
	OR	E
	JR	Z,.FILL_EOF
	LD	HL,(TCP_BULK_FILL)
	ADD	HL,DE
	LD	(TCP_BULK_FILL),HL
	OR	A			; A = D|E, nonzero
	RET
.FILL_EOF
	LD	HL,(TCP_BULK_FILL)
	LD	A,(TCP_BULK_FIN)
	LD	E,A			; D = 0
	ADD	HL,DE
	LD	(TCP_BULK_END),HL
	LD	A,1
	LD	(TCP_BULK_EOF),A
	OR	A
	RET
.FILL_NONE
	XOR	A
	RET
.FILL_FAIL
	LD	(TCP_LAST_FAIL),A
	RET				; CF still set

; Go-back-N from UNA; no further fast retransmit until MAX is acknowledged.
.GO_BACK
	LD	HL,(TCP_BULK_MAX)
	LD	(TCP_BULK_RECOVER),HL
	LD	HL,(TCP_BULK_UNA)
	LD	(TCP_BULK_NXT),HL
	XOR	A
	LD	(TCP_BULK_DUPACKS),A
	RET

; Account the ACK and window of the segment in RX_BUF.
.ON_ACK
	LD	A,(BULK_RX_TCP + 13)
	AND	TF_ACK
	RET	Z
	LD	A,(BULK_RX_TCP + 10)
	LD	H,A
	LD	A,(BULK_RX_TCP + 11)
	LD	L,A
	LD	DE,(TCP_BULK_ISS)
	OR	A
	SBC	HL,DE
	LD	(TCP_BULK_ACK),HL	; ACK as a stream offset
	LD	DE,(TCP_BULK_UNA)
	OR	A
	SBC	HL,DE
	LD	B,H
	LD	C,L			; BC = newly acknowledged octets
	LD	HL,(TCP_BULK_MAX)
	OR	A
	SBC	HL,DE
	OR	A
	SBC	HL,BC
	RET	C			; stale, or acknowledges unsent data
	LD	A,(BULK_RX_TCP + 14)
	LD	H,A
	LD	A,(BULK_RX_TCP + 15)
	LD	L,A
	LD	DE,(TCP_BULK_WIN)
	LD	(TCP_BULK_WIN),HL
	LD	A,B
	OR	C
	JR	NZ,.ACK_NEW
	; Duplicate ACK: same window, no data, something outstanding.
	OR	A
	SBC	HL,DE
	RET	NZ			; a window update, not a loss signal
	LD	HL,(TCP_RX_DATA_LEN)
	LD	A,H
	OR	L
	RET	NZ
	LD	HL,(TCP_BULK_MAX)
	LD	DE,(TCP_BULK_UNA)
	OR	A
	SBC	HL,DE
	RET	Z
	EX	DE,HL
	LD	DE,(TCP_BULK_RECOVER)
	OR	A
	SBC	HL,DE
	BIT	7,H
	RET	NZ			; this flight is already being resent
	LD	HL,TCP_BULK_DUPACKS
	INC	(HL)
	LD	A,(HL)
	CP	BULK_DUPACK
	RET	C
	JR	.GO_BACK
.ACK_NEW
	LD	DE,TCP_BULK_UNA32
	CALL	ADD32_BE_BC
	LD	HL,(TCP_BULK_ACK)
	LD	(TCP_BULK_UNA),HL
	; Outside recovery RECOVER trails UNA: a stale RECOVER more than 32 KB
	; behind would read as "still recovering" in the signed compares.
	EX	DE,HL
	LD	HL,(TCP_BULK_RECOVER)
	OR	A
	SBC	HL,DE
	DEC	HL			; RECOVER - UNA - 1 < 0: recovery is over
	BIT	7,H
	JR	Z,.RECOVERING
	LD	(TCP_BULK_RECOVER),DE
.RECOVERING
	; After a go-back the peer may already hold octets beyond NXT.
	LD	HL,(TCP_BULK_NXT)
	OR	A
	SBC	HL,DE
	BIT	7,H
	JR	Z,.NXT_OK
	LD	(TCP_BULK_NXT),DE
.NXT_OK
	XOR	A
	LD	(TCP_BULK_DUPACKS),A
.PROGRESS
	LD	A,BULK_TRIES
	LD	(TCP_BULK_RETRY),A
	LD	HL,BULK_RTO_INIT
	LD	(TCP_BULK_RTO),HL
	LD	(TCP_BULK_RTO_LEFT),HL
	RET
