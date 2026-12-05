; ======================================================
; FTP.EXE - stage 10 of the Sprinter RTL8019AS network kit.
;
;   FTP host filename [-u user] [-p pass] [-o output] [-y]
;   FTP /?
;
; Stage 1 (this build): cmdline parse, NIC init, resolve,
; ARP, open control TCP to port 21, read server banner,
; close.  Login + PASV + RETR + data transfer arrive in
; later stages.
;
; Test server: pyftpdlib on the host.
; ======================================================

EXE_VERSION		EQU 1

	DEVICE NOSLOT64K

	INCLUDE "macro.inc"
	INCLUDE "dss.inc"
	INCLUDE "memmap.inc"
	INCLUDE "rtl8019.inc"

	DEFINE USE_UTIL_EXIT_NO_NIC
	DEFINE USE_RTL_INIT_NORMAL
	DEFINE USE_RTL_SEND_FRAME
	DEFINE USE_RTL_SEND_FRAME_SG
	DEFINE USE_RTL_TX_CSUM		; TCP checksum summed during the DMA write
	DEFINE USE_RTL_WAIT_PTX
	DEFINE USE_RTL_RING_HAS_PACKET
	DEFINE USE_RTL_READ_PACKET
	DEFINE USE_ARP_BUILD_REQUEST
	DEFINE USE_ARP_ANSWER
	DEFINE USE_NETENV
	DEFINE USE_CMDL
	DEFINE USE_RESOLVE
	DEFINE USE_TCP
	DEFINE USE_TCP_RELIABLE_SEND
	DEFINE USE_TCP_BULK_SEND
	DEFINE USE_TCP_SIDE_FRAME	; TCP_SIDE_FRAME: ACK control during data
	DEFINE USE_TCP_ACK_OWED		; ACK_OWED before a disk flush
	DEFINE USE_TCP_RX_DIRECT	; GET payload straight into FTP_DATA_BUF
	DEFINE USE_FILE
	DEFINE USE_UTIL_PRINT_DEC_32
	DEFINE USE_UTIL_TPUT
	DEFINE USE_UTIL_TPUT_PROGRESS
	DEFINE USE_UTIL_PARSE_DEC32
	DEFINE USE_UTIL_FORMAT_DEC32
	DEFINE USE_FILE_APPEND

ARP_TIMEOUT_MS	EQU 3000
SCAN_C		EQU 0xAC

ETH_TYPE_ARP	EQU 0x0806
ETH_TYPE_IPV4	EQU 0x0800
ARP_OP_REPLY	EQU 2

ARP_FRAME_LEN	EQU 60
IP_HDR_LEN	EQU 20

FTP_CTRL_PORT	EQU 21

HOST_BUF_SIZE	EQU 64

	MODULE MAIN

	; DSS does not load the header: it reads hdr_size bytes of the file
	; and loads the rest at the code ORG, so the header ORG only places it
	; ahead of the code in the file.  Loading at 0x4100 instead of 0x4200
	; gives the image 256 more bytes below FTP_DATA_BUF (TELNET does the same).
	ORG 0x4000

EXE_HEADER
	DB "EXE"
	DB EXE_VERSION
	DW 0x0100
	DW 0
	DW 0
	DW 0
	DW 0
	DW 0
	DW START
	DW START
	DW 0x8000			; entry stack in WIN1 (own page);
					; START moves it into WIN2
	DS 234, 0

	ORG 0x4100

START
	CLAIM_RUNTIME_PAGE		; WIN2 is the caller's page until this runs
	LD	(CMDL_SOURCE_PTR),IX	; must precede every CALL/RST DSS
	PRINTLN MSG_BANNER

	XOR	A
	LD	(CANCELLED),A
	LD	(PUT_MODE),A		; USER_ABORT may run before the parse
	LD	(CTRL_PARKED),A		; TCP_SIDE_FRAME idle until the data phase
	LD	(ACCUM_LEN),A		; preserve reply tails across READ_REPLY calls
	LD	(ACCUM_LEN + 1),A
	LD	A,NO_HANDLE		; ... and it inspects both of these
	LD	(OUT_FH),A
	LD	HL,0
	LD	(FTP_DATA_LEN),HL
	LD	HL,0			; transfer size unknown until SIZE /
	LD	(EXPECTED_LEN),HL	; local seek fills it in
	LD	(EXPECTED_LEN + 2),HL
	LD	(RESUME_OFFSET),HL	; no -r / fresh file
	LD	(RESUME_OFFSET + 2),HL

	CALL	@CMDL.PARSE
	CALL	@CMDL.IS_HELP
	JP	NC,SHOW_HELP

	; --- Parse all flags FIRST so that GET_FLAG_VALUE consumes
	; their value tokens.  Otherwise something like
	;   FTP host -u alice -p secret PUT file.bin
	; would have GET_POSITIONAL B=1 return "alice" (the value
	; of -u, still unconsumed at that point) and we'd treat it
	; as the filename / verb.

	; -l / -n: directory-listing mode (no file download).
	XOR	A
	LD	(LIST_MODE),A
	LD	(NLST_MODE),A
	LD	A,'l'
	CALL	@CMDL.HAS_FLAG
	JR	C,.NO_LFLAG
	LD	A,1
	LD	(LIST_MODE),A
.NO_LFLAG
	LD	A,'n'
	CALL	@CMDL.HAS_FLAG
	JR	C,.NO_NFLAG
	LD	A,1
	LD	(LIST_MODE),A
	LD	(NLST_MODE),A
.NO_NFLAG

	; -y / -f: force overwrite without prompt (two spellings
	; for parity with the sprinter_wifi package).
	XOR	A
	LD	(FORCE_FLAG),A
	LD	A,'y'
	CALL	@CMDL.HAS_FLAG
	JR	NC,.SET_FORCE
	LD	A,'f'
	CALL	@CMDL.HAS_FLAG
	JR	C,.NO_FORCE
.SET_FORCE
	LD	A,1
	LD	(FORCE_FLAG),A
.NO_FORCE

	; -r: resume a GET -- append to the local file and ask the
	; server to skip what we already hold (REST).  Ignored for
	; PUT / listings.
	XOR	A
	LD	(RESUME_FLAG),A
	LD	A,'r'
	CALL	@CMDL.HAS_FLAG
	JR	C,.NO_RESUME
	LD	A,1
	LD	(RESUME_FLAG),A
.NO_RESUME

	; -d: dot progress instead of the "X / Y" counter line.  The
	; counter is repainted through the DSS console, which costs
	; transfer time; -d restores the old one-dot-per-flush output
	; so the two can be compared on the same transfer.
	XOR	A
	LD	(DOTS_FLAG),A
	LD	A,'d'
	CALL	@CMDL.HAS_FLAG
	JR	C,.NO_DOTS
	LD	A,1
	LD	(DOTS_FLAG),A
.NO_DOTS

	; -u user (optional, default = anonymous)
	XOR	A
	LD	(USER_OVERRIDE),A
	LD	A,'u'
	CALL	@CMDL.GET_FLAG_VALUE
	JR	C,.NO_USER
	LD	(USER_PTR),HL
	CALL	STRLEN_FROM_HL
	LD	(USER_LEN),A
	LD	A,1
	LD	(USER_OVERRIDE),A
	JR	.USER_OK
.NO_USER
	LD	HL,DEFAULT_USER
	LD	(USER_PTR),HL
	LD	A,DEFAULT_USER_LEN
	LD	(USER_LEN),A
.USER_OK

	; -p pass (optional)
	;   absent + -u absent -> "anonymous@" (legacy default).
	;   absent + -u given  -> empty (sending "anonymous@" with a
	;                         non-anonymous user is wrong).
	LD	A,'p'
	CALL	@CMDL.GET_FLAG_VALUE
	JR	C,.NO_PASS
	LD	(PASS_PTR),HL
	CALL	STRLEN_FROM_HL
	LD	(PASS_LEN),A
	JR	.PASS_OK
.NO_PASS
	LD	A,(USER_OVERRIDE)
	OR	A
	JR	NZ,.PASS_BLANK
	LD	HL,DEFAULT_PASS
	LD	(PASS_PTR),HL
	LD	A,DEFAULT_PASS_LEN
	LD	(PASS_LEN),A
	JR	.PASS_OK
.PASS_BLANK
	LD	HL,DEFAULT_PASS		; ptr unused when LEN=0
	LD	(PASS_PTR),HL
	XOR	A
	LD	(PASS_LEN),A
.PASS_OK

	; -o name (optional).  Stored for application after we
	; have determined GET vs PUT (the same flag flips the
	; local- or wire-side name depending on the mode).
	XOR	A
	LD	(HAS_OVR_O),A
	LD	A,'o'
	CALL	@CMDL.GET_FLAG_VALUE
	JR	C,.NO_O
	LD	(OVR_O_PTR),HL
	LD	A,1
	LD	(HAS_OVR_O),A
.NO_O

	; --- Now positionals.  Flag values are already marked
	; consumed, so GET_POSITIONAL skips over them.

	; positional 0: host[:port].  The token lives in writable
	; command-line RAM, so the ':' (if any) is replaced by a
	; NUL to terminate the host part in place.
	LD	B,0
	CALL	@CMDL.GET_POSITIONAL
	JP	C,USAGE_ERROR
	LD	A,(HL)
	OR	A
	JP	Z,USAGE_ERROR
	LD	(HOST_PTR),HL
	PUSH	HL
	LD	HL,FTP_CTRL_PORT
	LD	(CTRL_PORT),HL
	POP	HL
.PORT_SCAN
	LD	A,(HL)
	OR	A
	JR	Z,.PORT_DONE
	CP	':'
	JR	Z,.PORT_SPLIT
	INC	HL
	JR	.PORT_SCAN
.PORT_SPLIT
	LD	(HL),0			; terminate host at the colon
	INC	HL
	CALL	@UTIL.PARSE_DEC32	; -> DE:HL
	JP	C,USAGE_ERROR
	LD	A,D
	OR	E
	JP	NZ,USAGE_ERROR		; port > 65535
	LD	A,H
	OR	L
	JP	Z,USAGE_ERROR		; port 0
	LD	(CTRL_PORT),HL
.PORT_DONE

	; positional 1: filename, "PUT" verb, or (in list mode) the
	; directory path -- the latter is optional.
	XOR	A
	LD	(PUT_MODE),A
	LD	B,1
	CALL	@CMDL.GET_POSITIONAL
	JR	NC,.HAVE_POS1
	; No positional: only valid in listing modes.
	LD	A,(LIST_MODE)
	OR	A
	JP	Z,USAGE_ERROR
	LD	HL,EMPTY_STR
	LD	(FILENAME_PTR),HL
	XOR	A
	LD	(FILENAME_LEN),A
	JR	.NAME_OK
.HAVE_POS1
	; Is positional 1 the keyword "PUT"?  If so the caller
	; wants an upload; the filename is positional 2.
	CALL	IS_PUT_KW
	JR	NZ,.NOT_PUT
	; PUT + listing flags don't combine.
	LD	A,(LIST_MODE)
	OR	A
	JP	NZ,USAGE_ERROR
	LD	A,1
	LD	(PUT_MODE),A
	LD	B,2
	CALL	@CMDL.GET_POSITIONAL
	JP	C,USAGE_ERROR
.NOT_PUT
	LD	A,(HL)
	OR	A
	JP	Z,USAGE_ERROR
	; Wire-side and local-side defaults depend on mode:
	;   GET: wire = positional verbatim (server path is OK);
	;        local = basename of positional, so a server-side
	;        `pub/foo.zip` saves as `foo.zip` in CWD instead
	;        of trying to CHDIR pub\ locally.
	;   PUT: local = positional verbatim (file_lib CHDIRs
	;        into the directory before opening); wire =
	;        basename only (server has no concept of DSS
	;        paths and would otherwise create
	;        `C:\docs\foo.bin`).
	; -o overrides whichever side is mode-relevant just below.
	LD	A,(PUT_MODE)
	OR	A
	JR	NZ,.PUT_NAMES
	; GET path.
	LD	(FILENAME_PTR),HL
	CALL	STRLEN_FROM_HL
	LD	(FILENAME_LEN),A
	LD	HL,(FILENAME_PTR)
	CALL	@FILE.BASENAME
	LD	(OUTPUT_PTR),HL
	JR	.NAME_OK
.PUT_NAMES
	; PUT path.
	LD	(OUTPUT_PTR),HL
	CALL	@FILE.BASENAME
	LD	(FILENAME_PTR),HL
	CALL	STRLEN_FROM_HL
	LD	(FILENAME_LEN),A
.NAME_OK

	; Apply -o (already parsed and stored above).
	; Listing modes ignore it.
	LD	A,(HAS_OVR_O)
	OR	A
	JR	Z,.OVR_DONE
	LD	A,(LIST_MODE)
	OR	A
	JR	NZ,.OVR_DONE
	LD	HL,(OVR_O_PTR)
	LD	A,(PUT_MODE)
	OR	A
	JR	NZ,.OVR_WIRE
	LD	(OUTPUT_PTR),HL
	JR	.OVR_DONE
.OVR_WIRE
	LD	(FILENAME_PTR),HL
	CALL	STRLEN_FROM_HL
	LD	(FILENAME_LEN),A
.OVR_DONE

	; Pull NET_IP / NET_MAC.
	LD	HL,N_NET_IP
	LD	DE,OUR_IP
	CALL	@NETENV.REQUIRE_IP
	LD	HL,N_NET_MAC
	LD	DE,OUR_MAC
	CALL	@NETENV.REQUIRE_MAC

	; Init NIC.
	LD	A,1
	LD	(@ISA.ISA_SLOT),A
	CALL	@RTL.INIT_BASE
	JP	C,@UTIL.EXIT_NO_NIC
	CALL	@RTL.RESET
	JP	C,RESET_FAIL
	LD	HL,OUR_MAC
	LD	A,RCR_AB
	CALL	@RTL.INIT_NORMAL
	LD	HL,OUR_MAC
	LD	(@ARP.OUR_MAC_PTR),HL
	LD	HL,OUR_IP
	LD	(@ARP.OUR_IP_PTR),HL

	; Resolve host -> TARGET_IP.
	LD	HL,(HOST_PTR)
	LD	DE,TARGET_IP
	CALL	@RESOLVE.HOST
	JP	C,RESOLVE_FAIL

	CALL	@ISA.ISA_CLOSE
	PRINT MSG_RESOLVED
	LD	HL,(HOST_PTR)
	LD	C,DSS_PCHARS
	RST	DSS
	PRINT MSG_TO
	LD	HL,TARGET_IP
	CALL	PRINT_IPV4
	PRINT LINE_END
	CALL	@ISA.ISA_OPEN

	; ARP next hop for TARGET_IP (gateway when off-subnet) and
	; copy reply MAC into TARGET_MAC.
	LD	HL,TARGET_IP
	CALL	@RESOLVE.NEXT_HOP_FOR
	JP	C,ARP_TIMEOUT
	LD	HL,RESOLVE_NEXT_HOP_MAC
	LD	DE,TARGET_MAC
	LD	BC,6
	LDIR

	; Set up TCP control connection state.
	LD	HL,TARGET_IP
	LD	DE,TCP_REMOTE_IP
	LD	BC,4
	LDIR
	LD	HL,TARGET_MAC
	LD	DE,TCP_REMOTE_MAC
	LD	BC,6
	LDIR
	LD	HL,(CTRL_PORT)		; host[:port]; default 21
	LD	A,H
	LD	(TCP_REMOTE_PORT_HI),A
	LD	A,L
	LD	(TCP_REMOTE_PORT_LO),A

	CALL	@ISA.ISA_CLOSE
	PRINT MSG_CONNECTING
	CALL	@ISA.ISA_OPEN
	CALL	@TCP.OPEN
	JP	C,TCP_OPEN_FAIL
	CALL	@ISA.ISA_CLOSE
	PRINTLN MSG_CONNECTED
	CALL	@ISA.ISA_OPEN

	; Read server banner (220 ... \r\n).
	CALL	READ_REPLY
	JP	C,REPLY_FAIL
	CALL	PRINT_REPLY
	CALL	EXPECT_2XX
	JP	C,REPLY_BAD

	; USER <username>
	LD	HL,CMD_USER
	LD	BC,CMD_USER_LEN
	LD	DE,(USER_PTR)
	LD	A,(USER_LEN)
	CALL	SEND_CMD_ARG
	JP	C,TCP_FAIL
	CALL	READ_REPLY
	JP	C,REPLY_FAIL
	CALL	PRINT_REPLY
	; 2xx -> already authenticated, skip PASS.
	; 3xx -> server wants PASS.
	; Anything else -> auth refused.
	LD	A,(REPLY_CODE)
	CP	'2'
	JR	Z,.AUTH_OK
	CP	'3'
	JP	NZ,REPLY_BAD

	; PASS <password>
	LD	HL,CMD_PASS
	LD	BC,CMD_PASS_LEN
	LD	DE,(PASS_PTR)
	LD	A,(PASS_LEN)
	CALL	SEND_CMD_ARG
	JP	C,TCP_FAIL
	CALL	READ_REPLY
	JP	C,REPLY_FAIL
	CALL	PRINT_REPLY
	CALL	EXPECT_2XX
	JP	C,REPLY_BAD
.AUTH_OK

	; TYPE I
	LD	HL,CMD_TYPE_I
	LD	BC,CMD_TYPE_I_LEN
	CALL	SEND_CMD
	JP	C,TCP_FAIL
	CALL	READ_REPLY
	JP	C,REPLY_FAIL
	CALL	PRINT_REPLY
	CALL	EXPECT_2XX
	JP	C,REPLY_BAD

	; SIZE <file> (GET only, after TYPE I so binary size is
	; reported).  "213 <n>" fills EXPECTED_LEN -- the Y in the
	; "X / Y" progress line.  Servers without SIZE answer 5xx;
	; that is non-fatal, the total just stays unknown ("?").
	LD	A,(LIST_MODE)
	OR	A
	JR	NZ,.NO_SIZE
	LD	A,(PUT_MODE)
	OR	A
	JR	NZ,.NO_SIZE
	LD	HL,CMD_SIZE
	LD	BC,CMD_SIZE_LEN
	LD	DE,(FILENAME_PTR)
	LD	A,(FILENAME_LEN)
	CALL	SEND_CMD_ARG
	JP	C,TCP_FAIL
	CALL	READ_REPLY
	JP	C,REPLY_FAIL
	CALL	PRINT_REPLY
	LD	A,(REPLY_CODE)
	CP	'2'
	JR	NZ,.NO_SIZE
	LD	A,(REPLY_CODE + 1)
	CP	'1'
	JR	NZ,.NO_SIZE
	LD	A,(REPLY_CODE + 2)
	CP	'3'
	JR	NZ,.NO_SIZE
	LD	HL,REPLY_LINE		; text after "213 "
	CALL	@UTIL.PARSE_DEC32
	JR	C,.NO_SIZE
	LD	(EXPECTED_LEN),HL
	LD	(EXPECTED_LEN + 2),DE
.NO_SIZE

	; PASV
	LD	HL,CMD_PASV
	LD	BC,CMD_PASV_LEN
	CALL	SEND_CMD
	JP	C,TCP_FAIL
	CALL	READ_REPLY
	JP	C,REPLY_FAIL
	CALL	PRINT_REPLY
	CALL	EXPECT_2XX
	JP	C,REPLY_BAD
	CALL	PARSE_PASV
	JP	C,PASV_FAIL

	; Console output: the window is still open from READ_REPLY's
	; poll tick, and DSS must never be called through it.
	CALL	@ISA.ISA_CLOSE
	PRINT MSG_PASV_HDR
	LD	HL,PASV_IP
	CALL	PRINT_IPV4
	LD	A,':'
	CALL	PUTCHAR
	LD	A,(PASV_PORT_HI)
	LD	H,A
	LD	A,(PASV_PORT_LO)
	LD	L,A
	CALL	PRINT_DEC_HL
	PRINT LINE_END
	CALL	@ISA.ISA_OPEN

	; --- Open the local file ---
	;   GET  -> output, with overwrite prompt (file_lib).
	;   PUT  -> input,  read-only.
	;   LIST -> nothing (data streamed to console).
	LD	A,NO_HANDLE
	LD	(OUT_FH),A
	LD	A,(LIST_MODE)
	OR	A
	JR	NZ,.SKIP_FILE_OPEN
	CALL	@ISA.ISA_CLOSE
	LD	A,(PUT_MODE)
	OR	A
	JR	NZ,.OPEN_PUT
	; GET: mode 2 = -r (silent resume), 1 = -y/-f (silent
	; overwrite), 0 = prompt Overwrite/Resume/Cancel when the
	; file exists.  Whatever path ran, FILE_APPEND_SIZE holds
	; the resume offset (0 unless resuming) -- it feeds REST
	; and the absolute X in the progress display.
	LD	A,(RESUME_FLAG)
	OR	A
	LD	A,2
	JR	NZ,.GET_MODE
	LD	A,(FORCE_FLAG)
	OR	A
	LD	A,1
	JR	NZ,.GET_MODE
	XOR	A
.GET_MODE
	LD	HL,(OUTPUT_PTR)
	CALL	@FILE.OPEN_OUTPUT_ORC
	JP	C,FILE_FAIL
	LD	(OUT_FH),A
	LD	HL,(FILE_APPEND_SIZE)
	LD	(RESUME_OFFSET),HL
	LD	HL,(FILE_APPEND_SIZE + 2)
	LD	(RESUME_OFFSET + 2),HL
	CALL	@ISA.ISA_OPEN
	JR	.SKIP_FILE_OPEN
.OPEN_PUT
	LD	HL,(OUTPUT_PTR)
	CALL	@FILE.OPEN_INPUT
	JP	C,FILE_FAIL
	LD	(OUT_FH),A
	; Local file size -> EXPECTED_LEN (the Y in "X / Y"
	; progress): seek to end (position = size), rewind to
	; start.  ISA is still closed here (DSS needs PAGE3).
	LD	B,SEEK_END
	LD	HL,0
	LD	IX,0
	LD	C,DSS_MOVE_FP
	RST	DSS
	JR	C,.PUT_SIZE_DONE	; can't seek -> total stays "?"
	LD	(EXPECTED_LEN),IX
	LD	(EXPECTED_LEN + 2),HL
	LD	A,(OUT_FH)
	LD	B,SEEK_SET
	LD	HL,0
	LD	IX,0
	LD	C,DSS_MOVE_FP
	RST	DSS
	JP	C,FILE_FAIL		; must rewind or STOR sends nothing
.PUT_SIZE_DONE
	CALL	@ISA.ISA_OPEN
.SKIP_FILE_OPEN

	; --- Save control session ---
	LD	DE,CTRL_BACKUP
	CALL	@TCP.SAVE_CTX

	; --- Set up data session: PASV_IP / PASV_PORT, MAC same.
	LD	HL,PASV_IP
	LD	DE,TCP_REMOTE_IP
	LD	BC,4
	LDIR
	LD	A,(PASV_PORT_HI)
	LD	(TCP_REMOTE_PORT_HI),A
	LD	A,(PASV_PORT_LO)
	LD	(TCP_REMOTE_PORT_LO),A
	; Reset state for fresh open.
	XOR	A
	LD	(TCP_STATE),A

	CALL	@ISA.ISA_CLOSE
	PRINTLN MSG_OPENING_DATA
	CALL	@ISA.ISA_OPEN
	CALL	@TCP.OPEN
	JP	C,DATA_OPEN_FAIL

	; --- Save data session, restore control to send RETR ---
	LD	DE,DATA_BACKUP
	CALL	@TCP.SAVE_CTX
	LD	HL,CTRL_BACKUP
	CALL	@TCP.RESTORE_CTX

	; -r GET with a non-empty local file: REST <offset> tells
	; the server to resume from there.  A server without REST
	; support answers non-3xx -- appending the full body after
	; that would corrupt the file, so bail out with a hint.
	LD	A,(LIST_MODE)
	OR	A
	JR	NZ,.NO_REST
	LD	A,(PUT_MODE)
	OR	A
	JR	NZ,.NO_REST
	LD	HL,(RESUME_OFFSET)
	LD	DE,(RESUME_OFFSET + 2)
	LD	A,H
	OR	L
	OR	D
	OR	E
	JR	Z,.NO_REST
	; Build "REST <n>" in REPLY_LINE (dead between replies).
	; NOT FTP_SCRATCH: only 8 of its bytes are free --
	; FILENAME_PTR lives at +56, and a 6-digit offset
	; overwrote it, corrupting the RETR argument (the
	; v0.2.27 "-r" bug).
	PUSH	HL
	PUSH	DE
	LD	HL,CMD_REST
	LD	DE,REPLY_LINE
	LD	BC,CMD_REST_LEN
	LDIR
	POP	DE
	POP	HL
	LD	IX,REPLY_LINE + CMD_REST_LEN
	CALL	@UTIL.FORMAT_DEC_32	; IX -> past last digit
	PUSH	IX
	POP	HL
	LD	BC,REPLY_LINE
	OR	A
	SBC	HL,BC			; HL = total length
	LD	B,H
	LD	C,L
	LD	HL,REPLY_LINE
	CALL	SEND_CMD
	JP	C,TCP_FAIL
	CALL	READ_REPLY
	JP	C,REPLY_FAIL
	CALL	PRINT_REPLY
	LD	A,(REPLY_CODE)
	CP	'3'			; 350 = restart accepted
	JP	NZ,REST_REFUSED
.NO_REST

	; RETR / STOR / LIST / NLST depending on mode.
	LD	A,(LIST_MODE)
	OR	A
	JR	NZ,.SEND_LISTING
	LD	A,(PUT_MODE)
	OR	A
	JR	NZ,.SEND_STOR
	LD	HL,CMD_RETR
	LD	BC,CMD_RETR_LEN
	JR	.SEND_DC_CMD
.SEND_STOR
	LD	HL,CMD_STOR
	LD	BC,CMD_STOR_LEN
	JR	.SEND_DC_CMD
.SEND_LISTING
	LD	A,(NLST_MODE)
	OR	A
	JR	NZ,.SEND_NLST
	LD	HL,CMD_LIST
	LD	BC,CMD_LIST_LEN
	JR	.SEND_DC_CMD
.SEND_NLST
	LD	HL,CMD_NLST
	LD	BC,CMD_NLST_LEN
.SEND_DC_CMD
	LD	DE,(FILENAME_PTR)
	LD	A,(FILENAME_LEN)
	CALL	SEND_CMD_ARG
	JP	C,TCP_FAIL
	CALL	READ_REPLY
	JP	C,REPLY_FAIL
	CALL	PRINT_REPLY
	; Accept 1xx (preliminary "150 Opening...") or 2xx.
	LD	A,(REPLY_CODE)
	CP	'1'
	JR	Z,.RETR_OK
	CP	'2'
	JR	Z,.RETR_OK
	; If we sent NLST and the server doesn't know it (500), fall
	; back to LIST automatically -- some embedded FTP servers
	; (e.g. dmnas) implement only the "verbose" listing.
	LD	A,(NLST_MODE)
	OR	A
	JP	Z,REPLY_BAD
	LD	A,(REPLY_CODE)
	CP	'5'
	JP	NZ,REPLY_BAD
	; Suppress further NLST attempts and retry with LIST.
	XOR	A
	LD	(NLST_MODE),A
	PRINTLN MSG_NLST_FB
	LD	HL,CMD_LIST
	LD	BC,CMD_LIST_LEN
	JP	.SEND_DC_CMD
.RETR_OK

	; --- Save control, restore data ---
	LD	DE,CTRL_BACKUP
	CALL	@TCP.SAVE_CTX
	LD	HL,DATA_BACKUP
	CALL	@TCP.RESTORE_CTX
	LD	A,1
	LD	(CTRL_PARKED),A		; control frames now go to TCP_SIDE_FRAME

	; --- Data-channel transfer ---
	; TPUT_START reads the clock through DSS_SYSTIME, so the ISA
	; window (still open from the 150 reply's READ_REPLY) has to be
	; closed around it like any other DSS call.
	CALL	@ISA.ISA_CLOSE
	CALL	@UTIL.TPUT_START
	CALL	@ISA.ISA_OPEN
	LD	HL,0
	LD	(FTP_DATA_LEN),HL
	LD	(BODY_TOTAL_LO),HL
	LD	(BODY_TOTAL_HI),HL
	XOR	A
	LD	(PROG_CNT),A
	LD	A,(PUT_MODE)
	OR	A
	JP	NZ,.PUT_DATA_LOOP

	; GET / LIST: receive bytes from data session.
.DRXLP
	CALL	RX_PREPARE
	JP	C,FILE_FAIL
	CALL	@TCP.RECV
	JR	NC,.DRX_HAVE
	; CF=1: peer FIN or error.
	LD	A,(TCP_STATE)
	CP	3				; ST_CLOSE_WAIT
	JP	NZ,DATA_RX_FAIL
	; Drain trailing piggyback data if any.
	LD	HL,(TCP_RX_DATA_LEN)
	LD	A,H
	OR	L
	JR	Z,.DRX_DONE
	CALL	HANDLE_DATA_CHUNK
.DRX_DONE
	JR	.DATA_TRANSFER_DONE
.DRX_HAVE
	CALL	HANDLE_DATA_CHUNK
	JR	.DRXLP
.DATA_TRANSFER_DONE
	; Later RECVs (FIN wait, control reply) must not write into the
	; file buffer.
	LD	HL,0
	LD	(@TCP.RX_DIRECT_ROOM),HL
	; LIST mode: nothing local to flush or close.
	LD	A,(LIST_MODE)
	OR	A
	JR	NZ,.NOC
	; PUT mode: only the input handle to close (no flush).
	LD	A,(PUT_MODE)
	OR	A
	JR	NZ,.CLOSE_HANDLE

	; GET: flush buffered output to disk first.
	CALL	FLUSH_DATA
	JP	C,FILE_FAIL

.CLOSE_HANDLE
	LD	A,(OUT_FH)
	CP	NO_HANDLE
	JR	Z,.NOC
	; DSS file close (and the final progress repaint) need
	; PAGE3 restored -- FLUSH_DATA and the PUT loop leave the
	; ISA window open, and closing a DSS file with the window
	; open violates the ISA discipline.
	CALL	@ISA.ISA_CLOSE
	CALL	PRINT_PROGRESS		; final "X / Y" (X ends = Y)
	CALL	CLOSE_LOCAL_FILE
	CALL	@ISA.ISA_OPEN		; TCP.CLOSE below needs the chip
.NOC

	; Close data TCP. A PUT also needs the server's transfer result.
	CALL	@TCP.CLOSE
	JR	NC,.DATA_CLOSED
	LD	A,(PUT_MODE)
	OR	A
	JP	NZ,DATA_RX_FAIL
.DATA_CLOSED

	; Terminate the "X / Y" progress line (it ends with CR
	; only) so the server's "226 Transfer complete" banner
	; lands on a fresh line.  Console output needs the ISA
	; window shut; TCP.CLOSE above left it open.
	CALL	@ISA.ISA_CLOSE
	PRINT LINE_END
	CALL	@ISA.ISA_OPEN

	; Restore control session.
	XOR	A
	LD	(CTRL_PARKED),A
	LD	HL,CTRL_BACKUP
	CALL	@TCP.RESTORE_CTX

	; TCP_SIDE_FRAME has normally queued the reply in ACCUM_BUF and
	; ACKed it already.  If it could not (it arrived before the data
	; phase, or found no room), prompt for its retransmission.
	CALL	@TCP.SEND_DUP_ACK
	LD	A,(PUT_MODE)
	OR	A
	JR	NZ,.READ_TRANSFER_REPLY
	LD	HL,3000
	LD	(@TCP.RECV_TIMEOUT),HL
.READ_TRANSFER_REPLY
	CALL	READ_REPLY
	JR	NC,.TRANSFER_REPLY
	LD	A,(PUT_MODE)
	OR	A
	JP	NZ,REPLY_FAIL
	JR	.TRANSFER_VERIFIED
.TRANSFER_REPLY
	CALL	PRINT_REPLY
	LD	A,(PUT_MODE)
	OR	A
	JR	Z,.TRANSFER_VERIFIED
	LD	HL,REPLY_CODE
	LD	A,(HL)
	CP	'2'
	JP	NZ,REPLY_BAD
	INC	HL
	LD	A,(HL)
	INC	HL
	CP	'2'
	JR	NZ,.CHECK_250
	LD	A,(HL)
	CP	'6'
	JP	NZ,REPLY_BAD
	JR	.TRANSFER_VERIFIED
.CHECK_250
	CP	'5'
	JP	NZ,REPLY_BAD
	LD	A,(HL)
	CP	'0'
	JP	NZ,REPLY_BAD
.TRANSFER_VERIFIED

	; In GET / PUT print byte counter + KB/s.  In LIST skip
	; it -- the listing was already streamed to the console.
	LD	A,(LIST_MODE)
	OR	A
	JR	NZ,.SKIP_SUMMARY
	; The summary is pure console work (TPUT_REPORT also reads the
	; clock through DSS_SYSTIME): shut the ISA window for it and
	; reopen for the QUIT exchange below, which needs the chip.
	CALL	@ISA.ISA_CLOSE
	PRINT MSG_DONE_PRE
	LD	HL,(BODY_TOTAL_LO)
	LD	DE,(BODY_TOTAL_HI)
	CALL	@UTIL.PRINT_DEC_32
	LD	A,(PUT_MODE)
	OR	A
	JR	NZ,.SUM_SENT
	PRINTLN MSG_BYTES
	JR	.SUM_RATE
.SUM_SENT
	PRINTLN MSG_BYTES_SENT
.SUM_RATE
	LD	HL,(BODY_TOTAL_LO)
	LD	DE,(BODY_TOTAL_HI)
	CALL	@UTIL.TPUT_REPORT
	CALL	@ISA.ISA_OPEN
.SKIP_SUMMARY

	; QUIT
	LD	HL,CMD_QUIT
	LD	BC,CMD_QUIT_LEN
	CALL	SEND_CMD
	CALL	READ_REPLY
	JR	C,.QDONE		; FIN came with the reply: RECV ACKed it
	CALL	PRINT_REPLY
	; The server closes right after "221".  Take its FIN (RECV ACKs it)
	; so the FIN below acknowledges it too; otherwise the server resends
	; its FIN for its whole retransmission budget and ends with a RST.
	LD	HL,500
	LD	(@TCP.RECV_TIMEOUT),HL
	CALL	@TCP.RECV
.QDONE

	CALL	@TCP.CLOSE
	CALL	@ISA.ISA_CLOSE
	JP	@UTIL.EXIT_OK


; --------------------------------------------------------------------
; PUT (STOR): TCP.BULK_SEND streams the file through FTP_DATA_BUF as a
; ring with several segments in flight, resending what the server did not
; acknowledge, and ends the stream with an acknowledged FIN.  BULK_FILL
; below supplies the file in BULK_CHUNK reads and counts BODY_TOTAL.
; --------------------------------------------------------------------
.PUT_DATA_LOOP
	LD	A,1			; finish with FIN
	CALL	@TCP.BULK_SEND
	JP	NC,.DATA_TRANSFER_DONE
	LD	A,(TCP_LAST_FAIL)
	CP	BULK_FILE_ERR
	JP	Z,FILE_FAIL
	JP	DATA_RX_FAIL


; ------------------------------------------------------
; BULK_FILL: TCP.BULK_SEND producer for PUT.
;   In:  HL = ring destination, DE = bytes wanted; ISA window open.
;   Out: DE = bytes read (0 = EOF), window open; CF=1 abort with
;        A = BULK_FILE_ERR (DSS read error) or F_CANCEL (Esc/Ctrl+C).
; Every call is also the upload's breathing point: the window closes
; for the DSS read, the progress line and the key poll.
; ------------------------------------------------------
BULK_FILL
	CALL	@ISA.ISA_CLOSE
	LD	A,(OUT_FH)
	LD	C,DSS_READ_FILE
	RST	DSS
	JR	C,.IO_ERR
	PUSH	DE
	LD	HL,(BODY_TOTAL_LO)
	ADD	HL,DE
	LD	(BODY_TOTAL_LO),HL
	JR	NC,.NO_CARRY
	LD	HL,(BODY_TOTAL_HI)
	INC	HL
	LD	(BODY_TOTAL_HI),HL
.NO_CARRY
	LD	B,15
	CALL	PROGRESS_TICK_MASK	; repaints every 16th chunk (32 KB)
	CALL	BREATHE_AND_CHECK_KEY	; reopens the window
	POP	DE
	LD	A,@TCP.F_CANCEL
	RET
.IO_ERR
	CALL	@ISA.ISA_OPEN
	LD	A,BULK_FILE_ERR
	SCF
	RET


; ------------------------------------------------------
; TCP_SIDE_FRAME: TCP.RECV hook (USE_TCP_SIDE_FRAME), called for every
; frame that is not from the live session.  During the data phase the
; control connection still receives: the server sends "226" once it has
; closed the data socket, which for a file that fits its socket buffer is
; long before we have read the data.  RECV used to drop that reply, so it
; stayed unacknowledged for the rest of the transfer; a slow sink (a
; floppy, ~18 s) let the server's retransmissions run out and macOS reset
; the control connection.  Here an in-order control segment is queued in
; ACCUM_BUF, where READ_REPLY finds it, and ACKed at once; RECV's own
; paths ACK a FIN and re-ACK duplicates or out-of-order segments.
;   In:  frame in RX_BUF, ISA window open (inside RECV).
;   Out: the live (data) context unchanged.  Trashes AF, BC, DE, HL.
; ------------------------------------------------------
TCP_SIDE_FRAME
	LD	A,(CTRL_PARKED)
	OR	A
	RET	Z
	LD	DE,SIDE_SPILL
	CALL	@TCP.SAVE_CTX
	LD	HL,CTRL_BACKUP
	CALL	@TCP.RESTORE_CTX
	CALL	@TCP.IS_TCP_FROM_PEER
	JR	NC,.BACK
	LD	HL,0
	LD	(TCP_RX_DATA_LEN),HL	; RECV publishes only accepted bytes
	LD	A,(@TCP.RECV_UNACKED)	; the data session's delayed-ACK debt
	PUSH	AF
	LD	A,0x80			; scoped defer: the data ACK is ours below
	LD	(@TCP.RECV_UNACKED),A
	CALL	@TCP.RECV_FRAME
	POP	AF
	LD	(@TCP.RECV_UNACKED),A
	CALL	APPEND_TO_ACCUM
	JR	C,.BACK			; no room: drop it unACKed (RCV_NXT unsaved)
	LD	HL,(TCP_RX_DATA_LEN)
	LD	A,H
	OR	L
	CALL	NZ,@TCP.SEND_DUP_ACK
	LD	DE,CTRL_BACKUP
	CALL	@TCP.SAVE_CTX
.BACK
	LD	HL,SIDE_SPILL
	JP	@TCP.RESTORE_CTX


; ------------------------------------------------------
; READ_REPLY: read FTP reply (single- or multi-line).
; Accumulates bytes in ACCUM_BUF until a line of the form
; "ddd <text>" (3 digits + space) is found; that line is
; the final line of the reply.  Multi-line lines (anything
; before the final) are silently discarded.
;   Out: REPLY_CODE = 3 ASCII digits.
;        REPLY_LINE = ASCIIZ text after "ddd ".
;        CF=0 ok; CF=1 connection closed/error.
; ------------------------------------------------------
READ_REPLY
.LP
	CALL	FIND_LINE
	JR	NC,.HAVE
	; No \r\n yet -- need more data.
	CALL	@TCP.RECV
	JR	NC,.GOT
	; Conn closed or error.
	SCF
	RET
.GOT
	CALL	APPEND_TO_ACCUM
	JR	C,.FAIL			; overlong/malformed reply, never truncate it
	JR	.LP
.FAIL
	SCF
	RET
.HAVE
	; A line is in ACCUM_BUF[0..LINE_LEN-1].  Keep it in place
	; until it has been inspected/copied, then consume it.
	; Check first 4 bytes: 3 digits + ' ' = final.
	LD	HL,(LINE_LEN)
	LD	DE,4
	OR	A
	SBC	HL,DE
	JR	C,.IGNORE
	LD	HL,ACCUM_BUF
	LD	A,(HL)
	CALL	IS_DIGIT
	JR	NC,.IGNORE
	INC	HL
	LD	A,(HL)
	CALL	IS_DIGIT
	JR	NC,.IGNORE
	INC	HL
	LD	A,(HL)
	CALL	IS_DIGIT
	JR	NC,.IGNORE
	INC	HL
	LD	A,(HL)
	CP	' '
	JR	NZ,.IGNORE		; '-' or other -> continuation
	; Final line!  Copy code + text.
	LD	HL,ACCUM_BUF
	LD	DE,REPLY_CODE
	LD	BC,3
	LDIR
	; Copy text from ACCUM_BUF + 4 .. LINE_LEN-1 into REPLY_LINE.
	; The parser accepts a full FTP line, but the printable result
	; buffer is deliberately smaller; truncate only displayed text.
	LD	HL,(LINE_LEN)
	LD	DE,4
	OR	A
	SBC	HL,DE
	LD	B,H
	LD	C,L
	LD	A,B
	OR	C
	JR	NZ,.HAS_TEXT
	XOR	A
	LD	(REPLY_LINE),A
	JR	.RDONE
.HAS_TEXT
	LD	A,B
	OR	A
	JR	Z,.TEXT_LEN_OK
	LD	BC,REPLY_LINE_SIZE - 1
.TEXT_LEN_OK
	LD	HL,ACCUM_BUF + 4
	LD	DE,REPLY_LINE
	LDIR
	XOR	A
	LD	(DE),A
.RDONE
	CALL	CONSUME_LINE
	OR	A			; CF=0
	RET
.IGNORE
	; Continuation or non-code line; just fetch next line.
	CALL	CONSUME_LINE
	JR	.LP


; ------------------------------------------------------
; IS_DIGIT: A is '0'..'9' -> CF=1; else CF=0.
; ------------------------------------------------------
IS_DIGIT
	CP	'0'
	JR	C,.NO
	CP	'9' + 1
	JR	NC,.NO
	SCF
	RET
.NO
	OR	A
	RET


; ------------------------------------------------------
; FIND_LINE: search ACCUM_BUF for the first \r\n.
; If found, leave the line in place and set LINE_LEN.
; CONSUME_LINE removes it only after READ_REPLY has inspected it.
; Returns CF=0 on success.
; If no \r\n in buffer: CF=1 (caller must read more).
; ------------------------------------------------------
FIND_LINE
	LD	HL,ACCUM_BUF
	LD	BC,(ACCUM_LEN)
.SC
	LD	A,B
	OR	A
	JR	NZ,.HAVE2
	LD	A,C
	CP	2
	JR	C,.NF
.HAVE2
	LD	A,(HL)
	CP	13
	JR	NZ,.NX
	INC	HL
	LD	A,(HL)
	CP	10
	JR	Z,.FOUND
	DEC	HL
.NX
	INC	HL
	DEC	BC
	JR	.SC
.NF
	SCF
	RET
.FOUND
	; HL points to \n; line ends at HL-1 (\r).
	LD	DE,ACCUM_BUF + 1
	OR	A
	SBC	HL,DE
	LD	(LINE_LEN),HL
	OR	A
	RET


; ------------------------------------------------------
; CONSUME_LINE: remove LINE_LEN bytes plus CRLF from the
; front of ACCUM_BUF, preserving any pipelined next reply.
; ------------------------------------------------------
CONSUME_LINE
	LD	HL,(LINE_LEN)
	LD	DE,2
	ADD	HL,DE
	EX	DE,HL			; DE = consumed
	LD	HL,(ACCUM_LEN)
	OR	A
	SBC	HL,DE			; HL = remaining
	LD	(ACCUM_LEN),HL
	LD	B,H
	LD	C,L
	LD	A,B
	OR	C
	RET	Z
	LD	HL,ACCUM_BUF
	ADD	HL,DE
	LD	DE,ACCUM_BUF
	LDIR
	RET


; ------------------------------------------------------
; APPEND_TO_ACCUM: copy the bytes returned by TCP.RECV
; into ACCUM_BUF.  ACCUM_BUF holds one maximum incomplete
; FTP line plus one maximum Ethernet/TCP payload.  Reject
; malformed overlength input instead of ACKing and silently
; discarding bytes from the reply stream.
;   Out: CF=0 copied; CF=1 would overflow ACCUM_BUF.
; ------------------------------------------------------
APPEND_TO_ACCUM
	LD	BC,(TCP_RX_DATA_LEN)
	LD	A,B
	OR	C
	JR	Z,.OK
	; Available = ACCUM_BUF_SIZE - ACCUM_LEN.
	LD	HL,ACCUM_BUF_SIZE
	LD	DE,(ACCUM_LEN)
	OR	A
	SBC	HL,DE			; HL = available
	; Fail if available < count.
	LD	A,H
	CP	B
	JR	C,.OVERFLOW
	JR	NZ,.NOCAP
	LD	A,L
	CP	C
	JR	NC,.NOCAP
	JR	.OVERFLOW
.NOCAP
	; Dst = ACCUM_BUF + ACCUM_LEN.  Src = TCP_RX_DATA_PTR.
	LD	HL,ACCUM_BUF
	LD	DE,(ACCUM_LEN)
	ADD	HL,DE
	EX	DE,HL			; DE = dst
	LD	HL,(TCP_RX_DATA_PTR)
	PUSH	BC
	LDIR
	; Update ACCUM_LEN += count.
	POP	BC
	LD	HL,(ACCUM_LEN)
	ADD	HL,BC
	LD	(ACCUM_LEN),HL
	OR	A
	RET
.OVERFLOW
	SCF
	RET
.OK
	OR	A
	RET


; ------------------------------------------------------
; PRINT_REPLY: print "ddd text" to console.
;
; The ISA window is OPEN on entry: every call site reaches
; here straight out of READ_REPLY, and RECV's poll tick
; reopens the window before it returns.  Console output must
; therefore close it first.  Printing with the window mapped
; is the forbidden pattern in CLAUDE.md: DSS_PCHARS scrolls
; through BIOS WIN_MOVE, which remaps pages and restores
; SLOT1 by POPping -- over the ISA card instead of system
; RAM while the window is open.  That corrupts chip state
; and system memory, and the damage surfaces later as a
; wedged transfer rather than at the print itself.
; Restores the open window on exit, so callers keep the
; state they had.
; ------------------------------------------------------
PRINT_REPLY
	CALL	@ISA.ISA_CLOSE
	LD	HL,REPLY_CODE
	LD	B,3
.LP
	LD	A,(HL)
	PUSH	HL,BC
	CALL	PUTCHAR
	POP	BC,HL
	INC	HL
	DJNZ	.LP
	LD	A,' '
	CALL	PUTCHAR
	LD	HL,REPLY_LINE
	LD	C,DSS_PCHARS
	RST	DSS
	PRINT LINE_END
	JP	@ISA.ISA_OPEN


; ------------------------------------------------------
; EXPECT_2XX: return CF=0 if REPLY_CODE starts with '2',
; else CF=1.
; ------------------------------------------------------
EXPECT_2XX
	LD	A,(REPLY_CODE)
	CP	'2'
	JR	NZ,.NO
	OR	A
	RET
.NO
	SCF
	RET


; ------------------------------------------------------
; SEND_CMD: send a fixed verb + \r\n.
;   In: HL = verb string (no \r\n), BC = verb length.
;   Out: CF passed through from TCP.SEND.
; ------------------------------------------------------
SEND_CMD
	LD	DE,CMD_BUF
	PUSH	BC
	LDIR
	LD	A,13
	LD	(DE),A
	INC	DE
	LD	A,10
	LD	(DE),A
	POP	BC
	INC	BC
	INC	BC
	LD	HL,CMD_BUF
	JP	@TCP.SEND


; ------------------------------------------------------
; SEND_CMD_ARG: send "verb argstr\r\n".
;   In: HL = verb (incl trailing space), BC = verb length;
;       DE = arg (ASCIIZ-style with explicit length),
;       A = arg length.
; ------------------------------------------------------
SEND_CMD_ARG
	LD	(.ARG_PTR),DE
	LD	(.ARG_LEN),A
	LD	DE,CMD_BUF
	LDIR				; copy verb (incl trailing space)
	LD	HL,(.ARG_PTR)
	LD	A,(.ARG_LEN)
	OR	A
	JR	Z,.NOARG
	LD	C,A
	LD	B,0
	LDIR				; copy arg
	JR	.CRLF
.NOARG
	; Empty arg: drop the verb's trailing space so we send a
	; bare "LIST\r\n" / "NLST\r\n".  pyftpdlib 2.2.0 does not
	; trim the trailing whitespace and otherwise treats it as
	; a path " " that does not exist (550).
	DEC	DE
.CRLF
	LD	A,13
	LD	(DE),A
	INC	DE
	LD	A,10
	LD	(DE),A
	INC	DE
	; Total length = DE - CMD_BUF.
	LD	HL,CMD_BUF
	EX	DE,HL
	OR	A
	SBC	HL,DE
	LD	B,H
	LD	C,L
	LD	HL,CMD_BUF
	JP	@TCP.SEND
.ARG_PTR	EQU FTP_SCRATCH + 0
.ARG_LEN	EQU FTP_SCRATCH + 2


; ------------------------------------------------------
; PARSE_PASV: parse "227 ... (h1,h2,h3,h4,p1,p2)" from
; REPLY_LINE.  Fills PASV_IP (4 bytes BE) and
; PASV_PORT_HI/LO (port = p1*256 + p2).
;   Out: CF=0 ok; CF=1 parse error.
; ------------------------------------------------------
PARSE_PASV
	; Find '(' in REPLY_LINE.
	LD	HL,REPLY_LINE
.FP
	LD	A,(HL)
	OR	A
	JR	Z,.BAD
	CP	'('
	JR	Z,.GO
	INC	HL
	JR	.FP
.GO
	INC	HL			; past '('
	LD	DE,PASV_IP
	LD	B,4
.OCT
	CALL	PARSE_DEC_BYTE_LOC
	JR	C,.BAD
	LD	(DE),A
	INC	DE
	DEC	B
	JR	Z,.PORTH
	LD	A,(HL)
	CP	','
	JR	NZ,.BAD
	INC	HL
	JR	.OCT
.PORTH
	LD	A,(HL)
	CP	','
	JR	NZ,.BAD
	INC	HL
	CALL	PARSE_DEC_BYTE_LOC
	JR	C,.BAD
	LD	(PASV_PORT_HI),A
	LD	A,(HL)
	CP	','
	JR	NZ,.BAD
	INC	HL
	CALL	PARSE_DEC_BYTE_LOC
	JR	C,.BAD
	LD	(PASV_PORT_LO),A
	OR	A
	RET
.BAD
	SCF
	RET


; ------------------------------------------------------
; PARSE_DEC_BYTE_LOC: read 1..3 decimal digits at (HL),
; return byte in A; advance HL past digits.
; Preserves DE (caller PARSE_PASV uses it as IP pointer).
;   Out: CF=0 ok; CF=1 no digit consumed.
; ------------------------------------------------------
PARSE_DEC_BYTE_LOC
	PUSH	BC			; preserve caller's BC
	PUSH	DE
	LD	C,0
	LD	B,0			; digit count
.LP
	LD	A,(HL)
	CALL	IS_DIGIT
	JR	NC,.END
	SUB	'0'
	LD	D,A			; D is scratch -- restored by POP DE
	; C = C*10 + D
	LD	A,C
	ADD	A,A			; *2
	ADD	A,A			; *4
	ADD	A,C			; *5
	ADD	A,A			; *10
	ADD	A,D
	LD	C,A
	INC	HL
	INC	B
	LD	A,B
	CP	3
	JR	C,.LP
.END
	LD	A,B
	OR	A
	JR	Z,.BAD
	LD	A,C
	POP	DE
	POP	BC
	OR	A
	RET
.BAD
	POP	DE
	POP	BC
	SCF
	RET


; ------------------------------------------------------
; IS_PUT_KW: ZF=1 if (HL) is exactly "PUT" / "put" (3 chars,
; case-insensitive).  HL preserved.  Trashes A.
; ------------------------------------------------------
IS_PUT_KW
	PUSH	HL
	LD	A,(HL)
	OR	0x20			; force lower-case
	CP	'p'
	JR	NZ,.NO
	INC	HL
	LD	A,(HL)
	OR	0x20
	CP	'u'
	JR	NZ,.NO
	INC	HL
	LD	A,(HL)
	OR	0x20
	CP	't'
	JR	NZ,.NO
	INC	HL
	LD	A,(HL)
	OR	A
	JR	NZ,.NO			; must be terminator
	POP	HL
	XOR	A			; ZF=1
	RET
.NO
	POP	HL
	OR	1			; ZF=0
	RET


; ------------------------------------------------------
; STRLEN_FROM_HL: count bytes from (HL) until NUL.
;   Out: A = length (capped at 255).  HL preserved.
; ------------------------------------------------------
STRLEN_FROM_HL
	PUSH	HL
	LD	B,0
.LP
	LD	A,(HL)
	OR	A
	JR	Z,.D
	INC	HL
	INC	B
	JR	NZ,.LP
.D
	LD	A,B
	POP	HL
	RET


; ------------------------------------------------------
; HANDLE_DATA_CHUNK: dispatch the freshly-received chunk
; to APPEND_DATA (GET mode -- buffer for disk) or to
; PRINT_DATA_CHUNK (LIST mode -- straight to console).
; ------------------------------------------------------
HANDLE_DATA_CHUNK
	LD	A,(LIST_MODE)
	OR	A
	JP	NZ,PRINT_DATA_CHUNK
	JP	APPEND_DATA


; ------------------------------------------------------
; PRINT_DATA_CHUNK: emit TCP_RX_DATA_LEN bytes from
; TCP_RX_DATA_PTR to the console.  ISA window is briefly
; closed for the DSS_PCHARS call (console output uses
; PAGE3); to make PCHARS happy we temporarily null-
; terminate the chunk and restore the byte after.  Each
; chunk is one TCP segment (<= MSS), so the close window
; stays small enough that the chip's RX ring doesn't
; overflow during the print.
; ------------------------------------------------------
PRINT_DATA_CHUNK
	LD	HL,(TCP_RX_DATA_PTR)
	LD	BC,(TCP_RX_DATA_LEN)
	LD	A,B
	OR	C
	RET	Z
	PUSH	HL
	ADD	HL,BC
	LD	A,(HL)
	LD	(.SAVE_BYTE),A		; remember byte at chunk_end
	XOR	A
	LD	(HL),A			; null-terminate chunk for PCHARS
	POP	HL
	PUSH	HL
	PUSH	BC
	CALL	@ISA.ISA_CLOSE
	LD	C,DSS_PCHARS
	RST	DSS
	CALL	@ISA.ISA_OPEN
	POP	BC
	POP	HL
	ADD	HL,BC
	LD	A,(.SAVE_BYTE)
	LD	(HL),A			; restore the byte we clobbered
	; Update BODY_TOTAL too -- TPUT_REPORT uses it (we don't
	; print the count in -l mode, but the counter stays
	; consistent should somebody add a "-l verbose" later).
	LD	BC,(TCP_RX_DATA_LEN)
	LD	HL,(BODY_TOTAL_LO)
	ADD	HL,BC
	LD	(BODY_TOTAL_LO),HL
	RET	NC
	LD	HL,(BODY_TOTAL_HI)
	INC	HL
	LD	(BODY_TOTAL_HI),HL
	RET
.SAVE_BYTE	DB 0


; ------------------------------------------------------
; APPEND_DATA: append TCP_RX_DATA_LEN bytes from
; TCP_RX_DATA_PTR to FTP_DATA_BUF; flush to disk and
; reset on overflow.  Updates BODY_TOTAL.
; ------------------------------------------------------
APPEND_DATA
	LD	BC,(TCP_RX_DATA_LEN)
	LD	A,B
	OR	C
	RET	Z
	; Direct receive (RX_PREPARE) already put the payload at the end
	; of the buffer: only the counters move.
	LD	HL,(FTP_DATA_LEN)
	LD	DE,FTP_DATA_BUF
	ADD	HL,DE
	LD	DE,(TCP_RX_DATA_PTR)
	OR	A
	SBC	HL,DE
	JR	Z,.COUNT
	; Will (FTP_DATA_LEN + count) exceed FTP_DATA_BUF_SIZE?
	LD	HL,(FTP_DATA_LEN)
	ADD	HL,BC
	LD	DE,FTP_DATA_BUF_SIZE
	OR	A
	SBC	HL,DE
	JR	C,.NO_FLUSH
	CALL	FLUSH_PAUSE
	RET	C
.NO_FLUSH
	; Copy chunk.
	LD	HL,(TCP_RX_DATA_PTR)
	LD	BC,(TCP_RX_DATA_LEN)
	LD	DE,(FTP_DATA_LEN)
	PUSH	HL
	LD	HL,FTP_DATA_BUF
	ADD	HL,DE
	EX	DE,HL			; DE = dst, HL on stack = src
	POP	HL			; HL = src
	PUSH	BC			; save count for body counter
	LDIR
	POP	BC
.COUNT
	; FTP_DATA_LEN += count
	LD	HL,(FTP_DATA_LEN)
	ADD	HL,BC
	LD	(FTP_DATA_LEN),HL
	; BODY_TOTAL += count
	LD	HL,(BODY_TOTAL_LO)
	ADD	HL,BC
	LD	(BODY_TOTAL_LO),HL
	RET	NC
	LD	HL,(BODY_TOTAL_HI)
	INC	HL
	LD	(BODY_TOTAL_HI),HL
	RET


; ------------------------------------------------------
; PRINT_PROGRESS: in-place "X / Y" progress line with
; X = BODY_TOTAL, Y = EXPECTED_LEN.  BODY_TOTAL_LO/HI are
; not adjacent in BSS, so stage a contiguous 4-byte LE copy
; in FTP_SCRATCH (helper scratch, dead during transfers).
; ISA window must be CLOSED (DSS console output).
; Silent under -d, where PROGRESS_TICK owns the output line.
; Trashes everything.
; ------------------------------------------------------
PRINT_PROGRESS
	LD	A,(DOTS_FLAG)
	OR	A
	RET	NZ
	; X = RESUME_OFFSET + BODY_TOTAL: with -r the display shows
	; the absolute file position, not just this session's bytes.
	; Y (EXPECTED_LEN from SIZE) is absolute already.
	LD	HL,(BODY_TOTAL_LO)
	LD	DE,(RESUME_OFFSET)
	ADD	HL,DE
	LD	(FTP_SCRATCH),HL
	LD	HL,(BODY_TOTAL_HI)
	LD	DE,(RESUME_OFFSET + 2)
	ADC	HL,DE
	LD	(FTP_SCRATCH + 2),HL
	LD	HL,FTP_SCRATCH
	LD	DE,EXPECTED_LEN
	JP	@UTIL.TPUT_PROGRESS


; ------------------------------------------------------
; PROGRESS_TICK: per-flush progress output, ISA window CLOSED.
; Default: repaint the "X / Y" line every 4th flush (32 KB) --
; the DSS console repaint is slow enough to tax the transfer
; when done per flush; the final repaint is forced at close.
; Under -d: one dot per flush and nothing else, which is the
; cheapest output the loop can make.
; ------------------------------------------------------
PROGRESS_TICK
	LD	B,3
; PROGRESS_TICK_MASK: the same with the repaint mask in B (PUT ticks per
; 2 KB read and passes 15: one repaint per 32 KB).
PROGRESS_TICK_MASK
	LD	A,(DOTS_FLAG)
	OR	A
	JR	NZ,.DOT
	LD	A,(PROG_CNT)
	AND	B
	CALL	Z,PRINT_PROGRESS
	LD	HL,PROG_CNT
	INC	(HL)
	RET
.DOT
	LD	A,'.'
	LD	C,DSS_PUTCHAR
	RST	DSS
	RET


; ------------------------------------------------------
; RX_PREPARE: before each data-channel RECV of a GET, make room for one
; full segment (flushing if needed) and let RECV place an in-order
; payload straight at the end of FTP_DATA_BUF (TCP.RX_DIRECT_PTR/ROOM)
; instead of copying it out of RX_BUF.  A listing keeps the classic path.
;   In:  ISA window open.  Out: CF=1 DSS_WRITE error.
; ------------------------------------------------------
RX_PREPARE
	LD	A,(LIST_MODE)
	OR	A
	RET	NZ
	LD	HL,(FTP_DATA_LEN)
	LD	DE,FTP_DATA_BUF_SIZE - @TCP.RX_MSS + 1
	OR	A
	SBC	HL,DE
	JR	C,.ROOM_OK		; at least one full segment still fits
	CALL	FLUSH_PAUSE
	RET	C
.ROOM_OK
	LD	HL,(FTP_DATA_LEN)
	LD	DE,FTP_DATA_BUF
	ADD	HL,DE
	LD	(@TCP.RX_DIRECT_PTR),HL
	EX	DE,HL
	LD	HL,FTP_DATA_BUF + FTP_DATA_BUF_SIZE
	OR	A
	SBC	HL,DE
	LD	(@TCP.RX_DIRECT_ROOM),HL
	RET


; ------------------------------------------------------
; FLUSH_PAUSE: mid-transfer flush.  Acknowledge what RECV still holds
; back BEFORE the long write pause: with nothing unacknowledged the
; server has nothing to retransmit while we are away, and what it sends
; meanwhile fits the advertised window (18 of 25 usable ring pages).
; Without an ACK the delayed-ACK debt crossed the server's RTO during the
; pause (cwnd collapse, retransmit storms, recv timeouts).  Only an owed
; ACK goes out: a duplicate one makes macOS/BSD retransmit at once.
; Best-effort: a TX error here surfaces on the next real send.
;   In:  ISA window open.  Out: CF=1 DSS_WRITE error.
; ------------------------------------------------------
FLUSH_PAUSE
	CALL	@TCP.ACK_OWED
; FLUSH_MID: write the whole 512-byte file sectors the buffer holds and
; keep the tail (< 512 bytes past the last sector boundary of the FILE)
; at the start of the buffer.  DSS writes a partial sector by reading it
; from disk, patching it and writing it back; whole sectors go straight
; from FTP_DATA_BUF.  The file position after the buffer is
; RESUME_OFFSET + BODY_TOTAL, so tail = (its low 16 bits) AND 511.
FLUSH_MID
	LD	HL,(RESUME_OFFSET)
	LD	DE,(BODY_TOTAL_LO)
	ADD	HL,DE
	LD	A,H
	AND	1
	LD	B,A
	LD	C,L			; BC = tail
	LD	HL,(FTP_DATA_LEN)
	SBC	HL,BC			; CF=0 after AND
	JR	Z,FLUSH_DATA		; no whole sector in the buffer: write
	JR	NC,FLUSH_DATA.WRITE	; it all (never at the call sites,
					; which flush with > 6 KB buffered)
; FLUSH_DATA: write all of FTP_DATA_BUF to OUT_FH and reset.
;   Out: CF=0 ok, CF=1 DSS_WRITE error.
FLUSH_DATA
	LD	HL,(FTP_DATA_LEN)
	LD	BC,0
; .WRITE: HL = bytes to write from FTP_DATA_BUF (0 = none; DSS_WRITE must
; never see DE = 0, it would run a 64 KB LDIR), BC = tail kept after them.
.WRITE
	LD	A,H
	OR	L
	RET	Z
	PUSH	BC
	PUSH	HL
	; DSS console and file I/O must run with PAGE3 restored.
	CALL	@ISA.ISA_CLOSE
	CALL	PROGRESS_TICK
	POP	DE
	PUSH	DE
	LD	HL,FTP_DATA_BUF
	LD	A,(OUT_FH)
	LD	C,DSS_WRITE
	RST	DSS
	POP	DE			; DE = bytes written
	POP	BC			; BC = tail
	CALL	@ISA.ISA_OPEN		; keeps every register
	RET	C
	LD	(FTP_DATA_LEN),BC
	LD	A,B
	OR	C
	RET	Z
	LD	HL,FTP_DATA_BUF
	ADD	HL,DE
	LD	DE,FTP_DATA_BUF
	LDIR
	OR	A
	RET


; ------------------------------------------------------
; PRINT_CHUNK: legacy debug helper -- print a chunk as
; raw text (used by stage-1-style banner dumps).  Kept
; here so callers in older code paths keep working.
; ------------------------------------------------------
PRINT_CHUNK
	LD	HL,(TCP_RX_DATA_PTR)
	LD	BC,(TCP_RX_DATA_LEN)
.LP
	LD	A,B
	OR	C
	RET	Z
	LD	A,(HL)
	PUSH	HL
	PUSH	BC
	LD	C,DSS_PUTCHAR
	RST	DSS
	POP	BC
	POP	HL
	INC	HL
	DEC	BC
	JR	.LP


; ------------------------------------------------------
; WAIT_FOR_ARP_REPLY (matches TARGET_IP -> TARGET_MAC).
; ------------------------------------------------------
WAIT_FOR_ARP_REPLY
.LP
	CALL	@RTL.RING_HAS_PACKET
	JR	NZ,.HAVE
.TICK					; reached every pass: tick + key poll
	CALL	TICK_AND_CHECK_KEY
	JR	C,.TIMEOUT
	LD	HL,(TIMEOUT_MS_LEFT)
	DEC	HL
	LD	(TIMEOUT_MS_LEFT),HL
	LD	A,H
	OR	L
	JR	NZ,.LP
	JR	.TIMEOUT
.HAVE
	LD	HL,RX_HDR
	LD	DE,RX_BUF
	LD	BC,RX_BUF_SIZE
	CALL	@RTL.READ_PACKET
	JR	C,.TICK			; DMA error: tick (BNRY may not advance)
	LD	A,(RX_BUF + 12)
	CP	HIGH ETH_TYPE_ARP
	JR	NZ,.TICK
	LD	A,(RX_BUF + 13)
	CP	LOW ETH_TYPE_ARP
	JR	NZ,.TICK
	LD	A,(RX_BUF + 14 + 6)
	OR	A
	JR	NZ,.TICK
	LD	A,(RX_BUF + 14 + 7)
	CP	ARP_OP_REPLY
	JR	NZ,.TICK
	LD	HL,RX_BUF + 14 + 14
	LD	DE,TARGET_IP
	LD	B,4
.CMPIP
	LD	A,(DE)
	CP	(HL)
	JR	NZ,.TICK
	INC	HL
	INC	DE
	DJNZ	.CMPIP
	LD	HL,RX_BUF + 14 + 8
	LD	DE,TARGET_MAC
	LD	BC,6
	LDIR
	OR	A
	RET
.TIMEOUT
	SCF
	RET


; ------------------------------------------------------
; TICK_AND_CHECK_KEY: ~1 ms wait + Esc/Ctrl+C poll.
; BREATHE_AND_CHECK_KEY: same poll without the delay -- used by
; the PUT slice loop, which must service IRQs and the keyboard
; every segment without paying 1 ms each time.
; ------------------------------------------------------
BREATHE_AND_CHECK_KEY
	CALL	@ISA.ISA_CLOSE		; EI window: pending 50Hz IRQ is taken here
	JR	TICK_AND_CHECK_KEY.SCAN
TICK_AND_CHECK_KEY
	CALL	@ISA.ISA_CLOSE		; close window + EI BEFORE the delay so the
	CALL	@UTIL.DELAY_1MS		; 50Hz system IRQ is serviced during the wait
.SCAN
	LD	C,DSS_SCANKEY
	RST	DSS
	JR	Z,.NO_KEY
	LD	A,E
	CP	0x1B
	JR	Z,.CANCEL
	LD	A,B
	AND	KB_CTRL | KB_L_CTRL | KB_R_CTRL
	JR	Z,.NO_KEY
	LD	A,D
	CP	SCAN_C
	JR	Z,.CANCEL
	JR	.NO_KEY
.CANCEL
	LD	A,1
	LD	(CANCELLED),A
	CALL	@ISA.ISA_OPEN
	SCF
	RET
.NO_KEY
	CALL	@ISA.ISA_OPEN
	OR	A
	RET


RESET_FAIL
	CALL	@RTL.SNAPSHOT_REGS
	CALL	@ISA.ISA_CLOSE
	PRINT LINE_END
	PRINTLN MSG_E_RESET
	CALL	PRINT_REG_DUMP
	LD	B,EX_NET_ERR
	JP	@UTIL.EXIT_FAIL

SEND_FAIL
	CALL	@RTL.SNAPSHOT_REGS
	CALL	@ISA.ISA_CLOSE
	PRINT LINE_END
	PRINTLN MSG_E_SEND
	CALL	PRINT_REG_DUMP
	LD	B,EX_NET_ERR
	JP	@UTIL.EXIT_FAIL

ARP_TIMEOUT
	LD	A,(CANCELLED)
	OR	A
	JR	NZ,.CAN
	CALL	@RTL.SNAPSHOT_REGS
	CALL	@ISA.ISA_CLOSE
	PRINTLN MSG_E_ARP
	CALL	PRINT_REG_DUMP
	LD	B,EX_NET_ERR
	JP	@UTIL.EXIT_FAIL
.CAN
USER_ABORT
	; Order matters: the file work comes FIRST because FLUSH_DATA
	; repaints the "X / Y" line, which would otherwise land
	; between "Aborted" and "RESULT FAIL" and run into it.
	;
	; Keep what was already downloaded: flush the pending buffer
	; and close the file, so the partial result is resumable with
	; -r instead of losing the last block.  Nothing to flush when
	; no file is open (listing / abort before the open) or when
	; uploading (OUT_FH is then the read-side handle).
	LD	A,(OUT_FH)
	CP	NO_HANDLE
	JR	Z,.NOFH
	LD	A,(PUT_MODE)
	OR	A
	JR	NZ,.CLOSE_FH
	CALL	@ISA.ISA_OPEN		; FLUSH_DATA expects the window open
	CALL	FLUSH_DATA
	CALL	@ISA.ISA_CLOSE
	CALL	PRINT_PROGRESS		; final count = what is on disk now
.CLOSE_FH
	CALL	@ISA.ISA_CLOSE
	CALL	CLOSE_LOCAL_FILE
.NOFH
	CALL	@ISA.ISA_CLOSE
	PRINT LINE_END			; close the "X / Y" progress line
	PRINTLN MSG_ABORTED
	LD	B,EX_CANCEL
	JP	@UTIL.EXIT_FAIL


; ------------------------------------------------------
; CHECK_USER_CANCEL: leave through the abort path when the
; TCP layer failed because the user pressed Esc/Ctrl+C.  A
; cancel is a decision, not a fault: no error code and no
; register dump, which otherwise buried the "Aborted" line
; in diagnostics nobody asked for.  Returns only when the
; failure was a real one.  May be called with the ISA
; window open or closed.
; ------------------------------------------------------
CHECK_USER_CANCEL
	LD	A,(TCP_LAST_FAIL)
	CP	@TCP.F_CANCEL
	JP	Z,USER_ABORT
	RET

TCP_OPEN_FAIL
	CALL	CHECK_USER_CANCEL	; Esc/Ctrl+C exits quietly
	CALL	@RTL.SNAPSHOT_REGS
	CALL	@ISA.ISA_CLOSE
	PRINT LINE_END
	PRINT MSG_E_TCP_OPEN
	LD	A,(TCP_LAST_FAIL)
	CALL	@UTIL.PRINT_HEX_A
	PRINT LINE_END
	CALL	PRINT_REG_DUMP
	LD	B,EX_NET_ERR
	JP	@UTIL.EXIT_FAIL

RESOLVE_FAIL
	; @RESOLVE.LAST_FAIL: 1 usage, 2 no DNS1, 3 no GW, 4 ARP,
	; 5 DNS timeout (after DNS_RETRIES tries), 6 DNS parse/RCODE,
	; 7 cancel.  See wget.asm for the same handler.
	LD	A,(@RESOLVE.LAST_FAIL)
	CALL	@ISA.ISA_CLOSE
	PUSH	AF
	PRINT	MSG_E_RESOLVE
	POP	AF
	CALL	@UTIL.PRINT_HEX_A
	PRINT	LINE_END
	LD	B,EX_NET_ERR
	JP	@UTIL.EXIT_FAIL

REPLY_FAIL
	CALL	CHECK_USER_CANCEL	; Esc/Ctrl+C exits quietly
	CALL	@RTL.SNAPSHOT_REGS
	CALL	@ISA.ISA_CLOSE
	CALL	CLOSE_LOCAL_FILE
	PRINT LINE_END
	PRINTLN MSG_E_RECV
	CALL	PRINT_REG_DUMP
	LD	B,EX_NET_ERR
	JP	@UTIL.EXIT_FAIL

REPLY_BAD
	CALL	@ISA.ISA_CLOSE
	CALL	CLOSE_LOCAL_FILE
	PRINT LINE_END
	PRINTLN MSG_E_BAD_REPLY
	CALL	@ISA.ISA_OPEN
	CALL	@TCP.CLOSE
	CALL	@ISA.ISA_CLOSE
	LD	B,EX_SRV_ERR
	JP	@UTIL.EXIT_FAIL

TCP_FAIL
	CALL	CHECK_USER_CANCEL	; Esc/Ctrl+C exits quietly
	CALL	@RTL.SNAPSHOT_REGS
	CALL	@ISA.ISA_CLOSE
	CALL	CLOSE_LOCAL_FILE
	PRINT LINE_END
	PRINTLN MSG_E_TCP_SEND
	CALL	PRINT_REG_DUMP
	LD	B,EX_NET_ERR
	JP	@UTIL.EXIT_FAIL

PASV_FAIL
	CALL	@ISA.ISA_CLOSE
	PRINTLN MSG_E_PASV
	CALL	@ISA.ISA_OPEN
	CALL	@TCP.CLOSE
	CALL	@ISA.ISA_CLOSE
	LD	B,EX_SRV_ERR
	JP	@UTIL.EXIT_FAIL

DATA_OPEN_FAIL
	CALL	CHECK_USER_CANCEL	; Esc/Ctrl+C exits quietly
	CALL	@ISA.ISA_CLOSE
	CALL	CLOSE_LOCAL_FILE
	PRINT LINE_END
	PRINTLN MSG_E_DATA_OPEN
	LD	B,EX_NET_ERR
	JP	@UTIL.EXIT_FAIL

DATA_RX_FAIL
	CALL	CHECK_USER_CANCEL	; Esc/Ctrl+C exits quietly
	; Snapshot the chip BEFORE closing the window -- the REGS
	; line (BNRY/CURR/ISR incl. OVW) is the only way to tell a
	; wedged RX ring from a peer that simply went silent.
	CALL	@RTL.SNAPSHOT_REGS
	CALL	@ISA.ISA_CLOSE
	CALL	CLOSE_LOCAL_FILE
	PRINT LINE_END
	LD	HL,MSG_E_DATA_RX
	LD	A,(PUT_MODE)
	OR	A
	JR	Z,.PRINT_ERROR
	LD	HL,MSG_E_DATA_TX
.PRINT_ERROR
	LD	C,DSS_PCHARS
	RST	DSS
	; code = TCP layer verdict (02 = timeout, 03 = RST, ...),
	; ovw = RX-ring overflows this run (data was discarded).
	PRINT MSG_CODE
	LD	A,(TCP_LAST_FAIL)
	CALL	@UTIL.PRINT_HEX_A
	PRINT MSG_OVW
	LD	A,(RTL_RX_OVW_COUNT)
	CALL	@UTIL.PRINT_HEX_A
	PRINT MSG_TXF
	LD	A,(RTL_TX_FAIL_COUNT)
	CALL	@UTIL.PRINT_HEX_A
	PRINT LINE_END
	CALL	PRINT_REG_DUMP
	LD	B,EX_NET_ERR
	JP	@UTIL.EXIT_FAIL

FILE_FAIL
	CALL	@ISA.ISA_CLOSE
	; "Cancel" at the Overwrite/Resume/Cancel prompt is a user
	; decision, not an I/O error: file_lib already printed the
	; abort line, so just leave with the cancel status.
	LD	A,(FILE_CANCELLED)
	OR	A
	JR	Z,.REAL_ERR
	LD	B,EX_CANCEL
	JP	@UTIL.EXIT
.REAL_ERR
	PRINT LINE_END
	PRINTLN MSG_E_FILE
	CALL	CLOSE_LOCAL_FILE
	LD	B,EX_FILE_ERR
	JP	@UTIL.EXIT_FAIL

; DSS file close requires the ISA window to be closed.
CLOSE_LOCAL_FILE
	LD	A,(OUT_FH)
	CP	NO_HANDLE
	RET	Z
	LD	A,(OUT_FH)
	LD	C,DSS_CLOSE_FILE
	RST	DSS
	LD	A,NO_HANDLE
	LD	(OUT_FH),A
	RET

FAIL_NIC
	CALL	@RTL.SNAPSHOT_REGS
	CALL	@ISA.ISA_CLOSE
	CALL	PRINT_REG_DUMP
	LD	B,EX_NET_ERR
	JP	@UTIL.EXIT_FAIL


SHOW_HELP
	LD	HL,MSG_HELP
	LD	C,DSS_PCHARS
	RST	DSS
	JP	@UTIL.EXIT_OK


USAGE_ERROR
	PRINTLN MSG_USAGE_ERR
	LD	HL,MSG_HELP
	LD	C,DSS_PCHARS
	RST	DSS
	LD	B,1
	JP	@UTIL.EXIT_FAIL


REST_REFUSED
	; Control session is current and the ISA window is open;
	; close it for the console + exit path.
	CALL	@ISA.ISA_CLOSE
	PRINTLN MSG_E_NO_REST
	LD	B,EX_NET_ERR
	JP	@UTIL.EXIT_FAIL


PRINT_IPV4
	PUSH	HL,BC
	LD	B,4
.LP
	LD	A,(HL)
	CALL	PRINT_DEC_A
	INC	HL
	DEC	B
	JR	Z,.D
	PUSH	BC
	LD	A,'.'
	LD	C,DSS_PUTCHAR
	RST	DSS
	POP	BC
	JR	.LP
.D
	POP	BC,HL
	RET


PRINT_DEC_A
	PUSH	AF,BC,DE,HL
	LD	C,A
	LD	HL,DEC_BUF + 5
	LD	(HL),0
.LP
	LD	A,C
	LD	B,0
.SUB
	CP	10
	JR	C,.GOT
	SUB	10
	INC	B
	JR	.SUB
.GOT
	ADD	A,'0'
	DEC	HL
	LD	(HL),A
	LD	C,B
	LD	A,B
	OR	A
	JR	NZ,.LP
	LD	C,DSS_PCHARS
	RST	DSS
	POP	HL,DE,BC,AF
	RET


PRINT_DEC_HL
	PUSH	HL
	LD	A,H
	OR	L
	JR	NZ,.NZ
	LD	A,'0'
	CALL	PUTCHAR
	POP	HL
	RET
.NZ
	LD	B,0
.LP
	LD	A,H
	OR	L
	JR	Z,.PRT
	PUSH	BC
	CALL	DIV_HL_10
	POP	BC
	ADD	A,'0'
	PUSH	AF
	INC	B
	JR	.LP
.PRT
	LD	A,B
	OR	A
	JR	Z,.D
.OL
	POP	AF
	CALL	PUTCHAR
	DJNZ	.OL
.D
	POP	HL
	RET

DIV_HL_10
	LD	BC,0
	LD	DE,16
.LP
	ADD	HL,HL
	RL	C
	LD	A,C
	CP	10
	JR	C,.NS
	SUB	10
	LD	C,A
	INC	L
.NS
	DEC	E
	JR	NZ,.LP
	LD	A,C
	RET


PUTCHAR
	PUSH	AF,BC
	LD	C,DSS_PUTCHAR
	RST	DSS
	POP	BC,AF
	RET


PRINT_REG_DUMP
	PRINT MSG_REGS
	LD	HL,REG_NAMES
	LD	DE,@RTL.REG_SNAPSHOT
	LD	B,@RTL.REG_SNAPSHOT_LEN
.LP
	PUSH	BC,DE
.NCHR
	LD	A,(HL)
	INC	HL
	OR	A
	JR	Z,.ND
	CALL	PUTCHAR
	JR	.NCHR
.ND
	LD	A,'='
	CALL	PUTCHAR
	POP	DE,BC
	LD	A,(DE)
	CALL	@UTIL.PRINT_HEX_A
	LD	A,' '
	CALL	PUTCHAR
	INC	DE
	DJNZ	.LP
	PRINT LINE_END
	RET

REG_NAMES
	DB "CR",0
	DB "ISR",0
	DB "DCR",0
	DB "RCR",0
	DB "TCR",0
	DB "IMR",0
	DB "PSTART",0
	DB "PSTOP",0
	DB "BNRY",0
	DB "CURR",0


N_NET_IP	DB "NET_IP",0
N_NET_MAC	DB "NET_MAC",0


; ------- FTP command literals (no trailing \r\n) -------
CMD_USER	DB "USER "
CMD_USER_LEN	EQU $ - CMD_USER
CMD_PASS	DB "PASS "
CMD_PASS_LEN	EQU $ - CMD_PASS
CMD_TYPE_I	DB "TYPE I"
CMD_TYPE_I_LEN	EQU $ - CMD_TYPE_I
CMD_PASV	DB "PASV"
CMD_PASV_LEN	EQU $ - CMD_PASV
CMD_QUIT	DB "QUIT"
CMD_QUIT_LEN	EQU $ - CMD_QUIT
CMD_LIST	DB "LIST "
CMD_LIST_LEN	EQU $ - CMD_LIST
CMD_NLST	DB "NLST "
CMD_NLST_LEN	EQU $ - CMD_NLST
CMD_STOR	DB "STOR "
CMD_STOR_LEN	EQU $ - CMD_STOR
CMD_SIZE	DB "SIZE "
CMD_SIZE_LEN	EQU $ - CMD_SIZE
CMD_REST	DB "REST "
CMD_REST_LEN	EQU $ - CMD_REST
EMPTY_STR	DB 0
CMD_RETR	DB "RETR "
CMD_RETR_LEN	EQU $ - CMD_RETR
DEFAULT_USER	DB "anonymous"
DEFAULT_USER_LEN EQU $ - DEFAULT_USER
DEFAULT_PASS	DB "anonymous@"
DEFAULT_PASS_LEN EQU $ - DEFAULT_PASS


; TCP.RECV can return one 1460-byte segment.  Keeping 2048 bytes lets a
; <=512-byte partial FTP line survive while the next full segment is
; appended; the old 512-byte buffer silently discarded Modland's final
; "220 " line when its long greeting arrived in one segment.
ACCUM_BUF_SIZE	EQU 2048
REPLY_LINE_SIZE	EQU 256
CMD_BUF_SIZE	EQU 256


; ------- runtime BSS -----------------------
OUR_IP		EQU APP_BSS_BASE		; 4
OUR_MAC		EQU APP_BSS_BASE + 4		; 6
TARGET_IP	EQU APP_BSS_BASE + 10		; 4
TARGET_MAC	EQU APP_BSS_BASE + 14		; 6
TIMEOUT_MS_LEFT	EQU APP_BSS_BASE + 20		; 2
HOST_PTR	EQU APP_BSS_BASE + 22		; 2 (-> argv)
CANCELLED	EQU APP_BSS_BASE + 24		; 1
DEC_BUF		EQU APP_BSS_BASE + 26		; 6
ACCUM_LEN	EQU APP_BSS_BASE + 32		; 2
LINE_LEN	EQU APP_BSS_BASE + 34		; 2
REPLY_CODE	EQU APP_BSS_BASE + 36		; 3
PASV_PORT_HI	EQU APP_BSS_BASE + 39		; 1
PASV_PORT_LO	EQU APP_BSS_BASE + 40		; 1
PASV_IP		EQU APP_BSS_BASE + 41		; 4
FTP_SCRATCH	EQU APP_BSS_BASE + 48		; 8 usable (FILENAME_PTR sits at +56!)
FILENAME_PTR	EQU APP_BSS_BASE + 56		; 2
FILENAME_LEN	EQU APP_BSS_BASE + 58		; 1
OUTPUT_PTR	EQU APP_BSS_BASE + 59		; 2
OUT_FH		EQU APP_BSS_BASE + 61		; 1
BODY_TOTAL_LO	EQU APP_BSS_BASE + 62		; 2
ACCUM_BUF	EQU APP_BSS_BASE + 64		; ACCUM_BUF_SIZE
REPLY_LINE	EQU ACCUM_BUF + ACCUM_BUF_SIZE	; REPLY_LINE_SIZE
CMD_BUF		EQU REPLY_LINE + REPLY_LINE_SIZE ; CMD_BUF_SIZE
CTRL_BACKUP	EQU CMD_BUF + CMD_BUF_SIZE	; TCP_CTX_SIZE
DATA_BACKUP	EQU CTRL_BACKUP + TCP_CTX_SIZE	; TCP_CTX_SIZE
BODY_TOTAL_HI	EQU DATA_BACKUP + TCP_CTX_SIZE	; 2
FTP_DATA_LEN	EQU BODY_TOTAL_HI + 2		; 2
FORCE_FLAG	EQU FTP_DATA_LEN + 2		; 1 (-y / --yes)
USER_PTR	EQU FORCE_FLAG + 1		; 2 (-u / default DEFAULT_USER)
USER_LEN	EQU USER_PTR + 2		; 1
USER_OVERRIDE	EQU USER_LEN + 1		; 1 (1 if -u was given)
PASS_PTR	EQU USER_OVERRIDE + 1		; 2
PASS_LEN	EQU PASS_PTR + 2		; 1
LIST_MODE	EQU PASS_LEN + 1		; 1 (1 if -l or -n was given)
NLST_MODE	EQU LIST_MODE + 1		; 1 (1 if -n was given)
PUT_MODE	EQU NLST_MODE + 1		; 1 (1 if "PUT" verb was given)
HAS_OVR_O	EQU PUT_MODE + 1		; 1 (1 if -o was given)
OVR_O_PTR	EQU HAS_OVR_O + 1		; 2 (-> argv when HAS_OVR_O=1)
EXPECTED_LEN	EQU OVR_O_PTR + 2		; 4 (LE; total for "X / Y", 0 = unknown)
PROG_CNT	EQU EXPECTED_LEN + 4		; 1 (progress repaint decimator)
RESUME_FLAG	EQU PROG_CNT + 1		; 1 (1 if -r was given)
RESUME_OFFSET	EQU RESUME_FLAG + 1		; 4 (LE; local size at open, REST offset)
CTRL_PORT	EQU RESUME_OFFSET + 4		; 2 (LE; control port, default 21)
DOTS_FLAG	EQU CTRL_PORT + 2		; 1 (1 if -d was given)
CTRL_PARKED	EQU DOTS_FLAG + 1		; 1 (1 while the data ctx is live)
SIDE_SPILL	EQU CTRL_PARKED + 1		; TCP_CTX_SIZE (TCP_SIDE_FRAME)
FTP_APP_BSS_END	EQU SIDE_SPILL + TCP_CTX_SIZE

	ASSERT FTP_APP_BSS_END < RT_STACK_TOP - 0x0100

NO_HANDLE	EQU 0xFF
FTP_DATA_BUF_SIZE EQU 8192		; full 8 KB DSS file-I/O block
; PUT ring geometry for TCP.BULK_SEND: FTP_DATA_BUF is the ring, read in
; 2 KB chunks, so up to 6 KB (four 1460-byte segments) can be in flight.
BULK_RING	EQU FTP_DATA_BUF
BULK_RING_SIZE	EQU FTP_DATA_BUF_SIZE
BULK_CHUNK	EQU 2048
BULK_FILE_ERR	EQU 0x80		; TCP_LAST_FAIL value for a DSS read error


MSG_BANNER	DB "RTL8019AS FTP v",PACKAGE_VERSION,0
MSG_RESOLVED	DB "Resolved ",0
MSG_TO		DB " -> ",0
MSG_CONNECTING	DB "Connecting...",0
MSG_CONNECTED	DB "ok.",0
MSG_BANNER_HDR	DB "Server banner:",13,10,0
MSG_REGS	DB "REGS ",0
MSG_ABORTED	DB "Aborted by user (Esc/Ctrl+C).",0
MSG_E_RESET	DB "[E A0] RESET timeout",0
MSG_E_SEND	DB "[E A1] DMA write or PTX timeout",0
MSG_E_ARP	DB "ARP request timed out.",0
MSG_E_TCP_OPEN	DB "TCP connect failed, code 0x",0
MSG_E_RECV	DB "TCP recv failed.",0
MSG_E_RESOLVE	DB "[E] could not resolve host, code 0x",0
MSG_E_BAD_REPLY	DB "[E] FTP server returned non-2xx.",0
MSG_E_TCP_SEND	DB "[E] TCP send failed.",0
MSG_E_PASV	DB "[E] could not parse PASV reply.",0
MSG_E_NO_REST	DB "[E] server rejected REST (no resume). Rerun without -r.",0
MSG_PASV_HDR	DB "Data endpoint: ",0
MSG_OPENING_DATA DB "Opening data connection...",0
MSG_NLST_FB	 DB "[W] NLST not supported; retrying with LIST.",0
MSG_DONE_PRE	DB "Done. ",0
MSG_BYTES	DB " bytes received.",0
MSG_BYTES_SENT	DB " bytes sent.",0
MSG_E_DATA_OPEN	DB "[E] data connection failed.",0
MSG_E_DATA_RX	DB "[E] data recv failed",0
MSG_E_DATA_TX	DB "[E] data send failed",0
MSG_CODE	DB ", code 0x",0
MSG_OVW		DB " ovw 0x",0
MSG_TXF		DB " tx 0x",0
MSG_E_FILE	DB "[E] file create/write failed.",0
MSG_USAGE_ERR	DB "[E] usage: missing host or filename",0
MSG_HELP
	DB "Usage:",13,10
	DB "  FTP host[:port] filename   [-u user] [-p pass] [-o output] [-y|-f] [-r] [-d]",13,10
	DB "  FTP host[:port] PUT local  [-u user] [-p pass] [-o remote-name]",13,10
	DB "  FTP host[:port] [path] -l|-n  [-u user] [-p pass]",13,10
	DB "  FTP /?",13,10,13,10
	DB "  host[:port]  FTP server (IPv4 or hostname), port default 21.",13,10
	DB "  filename   remote file to download (default mode).",13,10
	DB "  PUT local  upload local file to server.",13,10
	DB "  path       remote directory to list (default: server CWD).",13,10
	DB "  -l         list a directory (LIST: verbose, ls -l style).",13,10
	DB "  -n         list a directory (NLST: terse, names only).",13,10
	DB "  -u user    FTP username (default: anonymous).",13,10
	DB "  -p pass    FTP password (default: anonymous@; empty",13,10
	DB "             when -u is given without -p).",13,10
	DB "  -o name    GET: alternate local output filename.",13,10
	DB "             PUT: alternate remote name on the server.",13,10
	DB "  -y, -f     overwrite local file without prompt (GET).",13,10
	DB "  -r         resume GET: append locally, REST on server.",13,10
	DB "  -d         dot progress instead of the KB counter (less",13,10
	DB "             console work, use it to compare throughput).",13,10,0
LINE_END	DB 13,10,0

	ENDMODULE


	INCLUDE "win2page.asm"
	INCLUDE "netenv_lib.asm"
	INCLUDE "cmdline_lib.asm"
	INCLUDE "isa.asm"
	INCLUDE "util.asm"
	INCLUDE "rtl8019.asm"
	INCLUDE "arp_lib.asm"
	INCLUDE "resolve_lib.asm"
	INCLUDE "dns_lib.asm"
	INCLUDE "tcp_lib.asm"
	INCLUDE "file_lib.asm"


FTP_IMAGE_END

RX_BUF_SIZE	EQU 1518

	MODULE MAIN

; TX_BUF sits in the shared-library BSS gap after TCP_BULK_BSS (FTP links
; no library that uses 0xAD34..0xAFFF), so the code may grow up to 0x8000.
TX_BUF		EQU TCP_BULK_BSS_BASE + TCP_BULK_BSS_SIZE
; The claimed WIN2 page has one exact 8 KB hole below LIBBSS_BASE.  Keep the
; file buffer there and move RX after the shared RTL/cmdline state instead of
; shortening the file-I/O block.  NETCFG/DHCP own parts of the intervening
; A200..A8FF range in their own executables; FTP links neither library, so its
; RX frame can safely occupy A17C..A76D before RESOLVE_BSS_BASE at A900.
FTP_DATA_BUF	EQU 0x8000
FTP_BSS_END	EQU FTP_DATA_BUF + FTP_DATA_BUF_SIZE
RX_HDR		EQU LIBBSS_BASE + LIBBSS_SIZE
RX_BUF		EQU RX_HDR + 4

	; Reject code growth or memory-map changes before either can create another
	; silent overlap.  Every bound is exclusive at its right-hand side.
	ASSERT FTP_DATA_BUF_SIZE = 8192
	ASSERT FTP_IMAGE_END <= FTP_DATA_BUF
	ASSERT TX_BUF + TCP_MAX_FRAME <= APP_BSS_BASE
	ASSERT FTP_BSS_END = LIBBSS_BASE
	ASSERT RX_HDR >= LIBBSS_BASE + LIBBSS_SIZE
	ASSERT RX_BUF + RX_BUF_SIZE <= RESOLVE_BSS_BASE

	ENDMODULE

	END MAIN.START
