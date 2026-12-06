; UNETRTL windowed sender. Included inside MODULE TCP, DLL only.
;
; One SEND carries the caller's whole buffer.  It is cut into segments of
; at most .SEG_MAX bytes (the peer's MSS, see .SPLIT) and up to
; min(PEER_WIN, 4 segments) bytes are in flight at once.  Offsets are
; relative to TCP_SEND_SEQ, the sequence of the buffer's first byte:
;   .PROGRESS  acknowledged (SND_UNA - SEND_SEQ),
;   .TX_OFF    next byte to put on the wire,
;   SND_NXT    the highest sequence ever sent (32-bit, may lead .TX_OFF
;              after a go-back-N rewind).
; TCP_ACK_WAIT_TARGET is the end of the buffer.  A retransmission timeout
; rewinds .TX_OFF to the acknowledged point (go-back-N).  Every ACK that
; moves SND_UNA restarts the timeout and the SEND_ATTEMPTS budget.
;
; The call-scoped statics below are safe because only one public TCP
; SEND may be pending at a time, whatever the channel (APEND_CH).
; Per-channel state lives in the swapped BSS tail. The caller's buffer is
; read only while the call (or its NERR_AGAIN continuation) is live.
SEND
	LD	(.CALL_LEN),BC
	LD	(.CALL_DATA),HL
	LD	HL,TCP_SND_UNA
	LD	DE,TCP_SEND_SEQ
	CALL	COPY_SEQ32
	LD	HL,TCP_SEND_SEQ
	LD	DE,TCP_ACK_WAIT_TARGET
	CALL	COPY_SEQ32
	LD	BC,(.CALL_LEN)
	LD	DE,TCP_ACK_WAIT_TARGET
	CALL	ADD32_BE_BC
	LD	HL,0
	LD	(.TX_OFF),HL
	LD	(.BEFORE),HL
	XOR	A
	LD	(TCP_PERSIST),A
	LD	(.FIN_SEEN),A
	; .SPLIT: an even number of equal segments.  Delayed-ACK receivers
	; (Windows: every second segment; Linux: once more than one MSS is
	; unacknowledged) then acknowledge the call's last segment at once
	; instead of after their 40..200 ms timer.  n = ceil(len / MSS);
	; an odd n > 1 becomes n + 1 segments of ceil(len / (n + 1)).
	LD	DE,(TCP_PEER_MSS)
	LD	HL,(.CALL_LEN)
	DEC	HL
	CALL	.DIV16			; BC = n - 1
	BIT	0,C
	JR	NZ,.SPLIT_DONE		; n even
	LD	A,B
	OR	C
	JR	Z,.SPLIT_DONE		; n = 1
	INC	BC
	INC	BC
	LD	D,B
	LD	E,C			; DE = n + 1
	LD	HL,(.CALL_LEN)
	DEC	HL
	CALL	.DIV16
	INC	BC
	LD	D,B
	LD	E,C
.SPLIT_DONE
	LD	(.SEG_MAX),DE
	CALL	.NEW_ATTEMPT
	JP	.TRANSMIT
.NEW_ATTEMPT
	LD	A,SEND_ATTEMPTS
	LD	(TCP_SEND_RETRY_LEFT),A
	LD	HL,SEND_ACK_TIMEOUT_MS
	LD	(TCP_PERSIST_INTERVAL),HL
	LD	(TCP_ATTEMPT_MS_LEFT),HL
	RET
.SLICE
	LD	A,1
	LD	(.WORK_LEFT+1),A
	RET
; One wire send OR one bounded receive step per asynchronous public call.
; Save the CALL address, so resume consumes its own fresh work quantum.
.STEP
	LD	HL,(@UNET.OPT_SLICE)
	LD	A,H
	OR	L
	RET	Z
.WORK_LEFT
	LD	A,1
	DEC	A
	LD	(.WORK_LEFT+1),A
	RET	Z
	POP	HL
	DEC	HL
	DEC	HL
	DEC	HL
	LD	(.NEXT+1),HL
	JP	.AGAIN
; Put the next segment on the wire when the window has room for it.
.TRANSMIT
	CALL	ACK_TARGET_MATCH
	JP	Z,.OK
	LD	HL,(TCP_PEER_WIN)
	LD	A,H
	OR	L
	JP	Z,.ZERO_WINDOW
	XOR	A
	LD	(TCP_PERSIST),A
	CALL	.PROGRESS
	EX	DE,HL
	LD	HL,(.TX_OFF)
	OR	A
	SBC	HL,DE			; HL = bytes in flight
	JR	NC,.IN_FLIGHT
	LD	(.TX_OFF),DE		; the peer acknowledged past a rewind
	LD	HL,0
.IN_FLIGHT
	LD	(.FLIGHT),HL
	; After a peer FIN nothing new goes out until everything sent is
	; acknowledged: a half-closing peer gets there and the call goes on, a
	; closed socket would answer new data with RST, which discards the
	; response saved with the FIN.  Its timeout ends SEND (.DATA_RTO).
	LD	A,(.FIN_SEEN)
	OR	A
	JR	Z,.MAY_SEND
	LD	A,H
	OR	L
	JP	NZ,.WAIT
.MAY_SEND
	LD	HL,(.SEG_MAX)
	ADD	HL,HL
	ADD	HL,HL			; at most four segments in flight
	LD	DE,(TCP_PEER_WIN)
	CALL	.MIN
	LD	DE,(.FLIGHT)
	OR	A
	SBC	HL,DE			; HL = usable window
	JP	C,.WAIT			; the peer shrank its window
	JP	Z,.WAIT
	PUSH	HL
	LD	DE,(.TX_OFF)
	LD	(.SEG_OFF),DE
	LD	HL,(.CALL_LEN)
	OR	A
	SBC	HL,DE			; HL = bytes never sent
	POP	DE			; DE = usable window
	JP	Z,.WAIT
	PUSH	DE
	LD	DE,(.SEG_MAX)
	CALL	.MIN			; HL = segment the split asks for
	EX	DE,HL
	POP	HL			; HL = usable window, DE = segment
	OR	A
	SBC	HL,DE
	ADD	HL,DE
	JR	NC,.SEG_DE
	; A window-limited piece goes only when nothing is in flight, the one
	; way to move at all; otherwise wait for the ACK (sender-side silly
	; window avoidance, RFC 1122 4.2.3.4).  This also keeps the segments
	; equal, which the delayed-ACK pairing of .SPLIT relies on.
	LD	DE,(.FLIGHT)
	LD	A,D
	OR	E
	JP	NZ,.WAIT
	EX	DE,HL
.SEG_DE
	LD	(.SAVE_LEN),DE
	; Take in what has arrived first: a waiting ACK may close the window
	; or acknowledge enough to change the plan.
	CALL	@RTL.RING_HAS_PACKET
	JP	NZ,.WAIT
	CALL	.STEP
	LD	HL,(.SEG_OFF)		; == .TX_OFF for new data
	LD	DE,(.SAVE_LEN)
	ADD	HL,DE
	LD	(.TX_OFF),HL
	; A window probe enters here: its octet stays unsent in .TX_OFF terms,
	; since a closed window normally drops it.
.WIRE
	LD	HL,(.CALL_DATA)
	LD	DE,(.SEG_OFF)
	ADD	HL,DE
	LD	(.SAVE_DATA),HL
	CALL	BUILD_DATA		; sequence SEND_SEQ + .SEG_OFF
	LD	HL,TCP_SEND_SEQ
	LD	DE,.END
	CALL	COPY_SEQ32
	LD	HL,(.SEG_OFF)
	LD	BC,(.SAVE_LEN)
	ADD	HL,BC
	LD	B,H
	LD	C,L
	LD	DE,.END
	CALL	ADD32_BE_BC		; .END = sequence after this segment
	LD	HL,.END+3
	LD	DE,TCP_SND_NXT+3
	CALL	UPDATE_SEND_ACK.ACK_DIFF
	JP	M,.KEEP_HIGH
	LD	HL,.END
	LD	DE,TCP_SND_NXT
	CALL	COPY_SEQ32
.KEEP_HIGH
	XOR	A
	LD	(TCP_PROBE_LIVE),A
	LD	HL,(.SAVE_DATA)
	LD	(@RTL.TX_PAY_PTR),HL
	LD	HL,(.SAVE_LEN)
	LD	(@RTL.TX_PAY_LEN),HL
	LD	HL,@MAIN.TX_BUF
	LD	BC,54
	LD	DE,@MAIN.TX_BUF + 14 + IP_HDR_LEN + 16
	CALL	@RTL.SEND_FRAME_SG_CSUM
	JP	C,FAIL_SEND
	JP	.TRANSMIT
.ZERO_WINDOW
	LD	A,(TCP_PERSIST)
	OR	A
	JP	NZ,.WAIT
	INC	A
	LD	(TCP_PERSIST),A
	LD	(TCP_PROBE_LIVE),A
	; Whatever is past the closed window goes again once it opens.
	CALL	.PROGRESS
	LD	(.TX_OFF),HL
	CALL	.NEW_ATTEMPT
	JP	.WAIT
.PROBE
	; One octet at SND.UNA elicits the lost window update. It may be
	; accepted when the window opens; normal cumulative ACK accounts for it.
	CALL	.PROGRESS
	LD	(.SEG_OFF),HL
	LD	HL,1
	LD	(.SAVE_LEN),HL
	CALL	.STEP
	JP	.WIRE
.WAIT
	CALL	.STEP
	LD	A,ACK_WAIT_ACTIVE
	LD	(TCP_ACK_WAIT_STATE),A
	LD	HL,(@UNET.OPT_SLICE)
	LD	A,H
	OR	L
	JR	Z,.BLOCK_WAIT
	; One paced tick plus one ring poll. No loop over foreign traffic.
	CALL	@MAIN.TICK_AND_CHECK_KEY
	JP	C,RECV.CANCEL
	LD	HL,1
	JR	.QUANTUM_READY
.BLOCK_WAIT
	LD	HL,(TCP_ATTEMPT_MS_LEFT)
.QUANTUM_READY
	LD	(.QUANTUM),HL
	LD	(RECV_TIMEOUT),HL
	CALL	RECV
	PUSH	AF
	; Charge protocol time independently of the public work quantum.
	; RECV exposes its unused poll budget. Charge at least one tick
	; so immediate events cannot freeze the retry/persist budget.
	LD	HL,(.QUANTUM)
	LD	DE,(TCP_TIMEOUT_LEFT)
	OR	A
	SBC	HL,DE
	LD	A,H
	OR	L
	JR	NZ,.ELAPSED
	INC	HL
.ELAPSED
	EX	DE,HL
	LD	HL,(TCP_ATTEMPT_MS_LEFT)
	OR	A
	SBC	HL,DE
	LD	(TCP_ATTEMPT_MS_LEFT),HL
	POP	AF
	JR	NC,.EVENT
	CALL	ACK_TARGET_MATCH
	JP	Z,.OK
	LD	A,(TCP_LAST_FAIL)
	CP	F_OTHER
	JR	NZ,.WAIT_ERROR
	LD	HL,(@UNET.OPT_SLICE)
	LD	A,H
	OR	L
	JP	NZ,.WAIT		; yield with the receive continuation parked
	CALL	@UNET.DROP_FOREIGN_UDP	; blocking calls never return AGAIN
	JR	.EVENT
.WAIT_ERROR
	; A peer FIN ends nothing by itself: a half-closed peer still takes
	; the rest of the buffer, and its ACKs for segments that crossed the
	; FIN may follow it.  Only a timeout after the FIN is NERR_CLOSED
	; (.EXPIRED), without retransmitting into a closed stream.
	CP	F_CLOSED
	JR	NZ,.NOT_FIN
	LD	(.FIN_SEEN),A
	JR	.EVENT
.NOT_FIN
	CP	F_TIMEOUT
	SCF
	RET	NZ                         ; RST/cancel/NIC remain distinct
.EVENT
	CALL	ACK_TARGET_MATCH
	JP	Z,.OK
	LD	HL,(TCP_ATTEMPT_MS_LEFT)
	LD	A,H
	OR	L
	JR	Z,.EXPIRED
	LD	HL,(TCP_PEER_WIN)
	LD	A,H
	OR	L
	JR	Z,.STILL_ZERO
	LD	A,(TCP_PERSIST)
	OR	A
	JR	NZ,.RESTART		; the window reopened
	CALL	.PROGRESS
	LD	DE,(.BEFORE)
	OR	A
	SBC	HL,DE
	JP	Z,.TRANSMIT		; no new ACK; a window update may add room
.RESTART
	CALL	.PROGRESS
	LD	(.BEFORE),HL
	CALL	.NEW_ATTEMPT
	JP	.TRANSMIT
.STILL_ZERO
	LD	A,(TCP_PERSIST)
	OR	A
	JP	Z,.ZERO_WINDOW
	JP	.WAIT
.EXPIRED
	LD	A,(TCP_PERSIST)
	OR	A
	JR	Z,.DATA_RTO
	LD	A,(TCP_PROBE_LIVE)
	OR	A
	JR	Z,.RETRY
	LD	A,SEND_ATTEMPTS+1           ; living peer never burns data retries
	LD	(TCP_SEND_RETRY_LEFT),A
	JR	.RETRY
.DATA_RTO
	; Unacknowledged data after a peer FIN: the stream is closing, so do
	; not retransmit into it (persist probes above keep running).
	LD	A,(.FIN_SEEN)
	OR	A
	JR	NZ,.FAIL_A
.RETRY
	LD	HL,TCP_SEND_RETRY_LEFT
	DEC	(HL)
	JR	Z,.TIMEOUT
	LD	HL,(TCP_PERSIST_INTERVAL)
	LD	A,(TCP_PERSIST)
	OR	A
	JR	Z,.REARM
	LD	DE,4000
	OR	A
	SBC	HL,DE
	ADD	HL,DE
	JR	NC,.REARM
	ADD	HL,HL
.REARM
	LD	(TCP_PERSIST_INTERVAL),HL
	LD	(TCP_ATTEMPT_MS_LEFT),HL
	LD	A,(TCP_PERSIST)
	OR	A
	JP	NZ,.PROBE
	; Go-back-N: everything past the acknowledged point goes again.
	CALL	.PROGRESS
	LD	(.TX_OFF),HL
	JP	.TRANSMIT
.AGAIN
	LD	A,F_AGAIN
	JP	FAIL_A
.TIMEOUT
	LD	A,F_TIMEOUT
.FAIL_A
	JP	FAIL_A
.OK
	XOR	A
	LD	(TCP_ACK_WAIT_STATE),A
	LD	(TCP_LAST_FAIL),A
	RET
; CLOSE rebuilds its FIN/RST at SND_UNA.
.RESTORE_SEQ
	LD	HL,TCP_SND_UNA
	LD	DE,TCP_SND_NXT
	JP	COPY_SEQ32
; HL = acknowledged bytes of the call (SND_UNA - SEND_SEQ, mod 65536).
.PROGRESS
	LD	A,(TCP_SND_UNA+3)
	LD	L,A
	LD	A,(TCP_SND_UNA+2)
	LD	H,A
	LD	A,(TCP_SEND_SEQ+3)
	LD	E,A
	LD	A,(TCP_SEND_SEQ+2)
	LD	D,A
	OR	A
	SBC	HL,DE
	RET
; HL = min(HL, DE), unsigned.
.MIN
	OR	A
	SBC	HL,DE
	ADD	HL,DE
	RET	C
	EX	DE,HL
	RET
; BC = HL / DE, HL = remainder.  DE <= 0x7FFF.
.DIV16
	LD	B,H
	LD	C,L
	LD	HL,0
	LD	A,16
.DIV_LP
	SLA	C
	RL	B
	ADC	HL,HL
	SBC	HL,DE
	JR	NC,.DIV_ONE
	ADD	HL,DE
	JR	.DIV_NEXT
.DIV_ONE
	INC	C
.DIV_NEXT
	DEC	A
	JR	NZ,.DIV_LP
	RET
.CALL_LEN	DW	0
.CALL_DATA	DW	0
.SAVE_LEN	DW	0
.SAVE_DATA	DW	0
.SEG_OFF	DW	0
.SEG_MAX	DW	0
.TX_OFF	DW	0
.FLIGHT	DW	0
.FIN_SEEN	DB	0
.BEFORE	DW	0
.QUANTUM	DW	0
.END	DS	4,0
; Only one public TCP SEND may be pending, independent of channel swaps.
.NEXT	LD	HL,0
	JP	(HL)
SEND_RESUME
	LD	(SEND.CALL_LEN),BC
	LD	(SEND.CALL_DATA),HL
	CALL	SEND.SLICE
	JP	SEND.NEXT
