; ======================================================
; RTL8019AS / DP8390 driver primitives for Sprinter DSS.
;
; All routines assume ISA.ISA_OPEN has been called: the ISA
; window is mapped into 0xC000..0xFFFF and chip registers are
; accessed as memory at the chip's base address + offset.
;
; The chip's window base is held at runtime in RTL_BASE_PTR
; (memmap.inc).  Every public driver function loads IX from
; that variable on entry and addresses registers as
; `(IX + RTL_xxx_OFF)`.  Apps must call RTL.INIT_BASE before
; any other RTL.* function so RTL_BASE_PTR is populated -- it
; either reads N_NET_RTL_IOBASE from the env or auto-scans the
; standard NE2000 candidate bases (0x200..0x3E0 step 0x20).
;
; Routines do NOT toggle the ISA window themselves -- callers
; manage open/close around the inner loops.
;
; Public API (low-level chip primitives are always assembled;
; higher-level helpers are gated by USE_RTL_<name>):
;   RTL.INIT_BASE        find chip / honour RTL_IOBASE; set
;                        RTL_BASE_PTR.  CF=0 OK, CF=1 no chip.
;   RTL.RESET            full NE2000-style reset.
;   RTL.PROBE_ID         read 8019ID0/ID1 -> ID0_RAW, ID1_RAW.
;   RTL.PROBE_PRESENT    bus-latch-defeating presence test.
;   RTL.SNAPSHOT_REGS    capture 10 diagnostic regs.
;   RTL.READ_PROM        read 32 bytes of PROM into (HL).
;   RTL.DMA_READ         remote DMA read.
;   RTL.DMA_WRITE        remote DMA write.
;   RTL.INIT_NORMAL      full chip init for normal TX/RX.
;   RTL.INIT_LOOPBACK    chip init for internal MAC loopback.
;   RTL.WAIT_PTX         poll ISR.PTX with timeout.
;   RTL.SEND_FRAME       DMA-write + TX trigger + wait PTX.
;   RTL.RING_HAS_PACKET  is RX ring non-empty?
;   RTL.READ_PACKET      read 4-byte header + body, advance BNRY.
;   RTL.PEEK_PACKET      read without advancing BNRY (optional).
;   RTL.COMMIT_PACKET    advance BNRY after a successful peek.
;
; License: BSD 3-Clause
; ======================================================

	IFNDEF	_RTL8019
	DEFINE	_RTL8019

	; INIT_BASE's TRY_ENV_OVERRIDE parses the canonical
	; "S/#HHH" env value via UTIL.PARSE_HEX_NIBBLE; ensure it
	; is enabled before util.asm is pulled in.
	IFNDEF USE_UTIL_PARSE_HEX_BYTE
	DEFINE USE_UTIL_PARSE_HEX_BYTE
	ENDIF

	; RTL_SPLIT_READ: READ_PACKET reads a frame's headers first and asks
	; where the rest goes -- TCP.RX_SPLIT_DEST in the FTP/WGET EXEs,
	; UNET.RX_SPLIT_DEST in the DLL (TCP payload straight to the RECV
	; caller).
	IFDEF	USE_TCP_RX_DIRECT
	DEFINE	RTL_SPLIT_READ
	ENDIF
	IFDEF	UNET_DLL
	DEFINE	RTL_SPLIT_READ
	ENDIF

	INCLUDE "rtl8019.inc"
	INCLUDE "isa.inc"
	INCLUDE "util.asm"
	INCLUDE "dss.inc"		; DSS_ENVIRON, ENV_GET/SET

; Timeouts in arbitrary inner-loop units, calibrated empirically.
RTL_RESET_LOOPS		EQU 8000		; ~ ISR.RST poll budget
RTL_RDC_LOOPS		EQU 4000		; remote DMA complete budget
RTL_PROBE_TRIES		EQU 3			; presence-probe attempts (cold HW)
RTL_PROBE_SETTLE	EQU 64			; DJNZ count: ISA settle before read-back
RTL_HDR_RETRIES	EQU 4			; RX header re-read attempts before drop
; Inter-byte busy waits do not lengthen the active ISA strobe.  They only keep
; MMU3 mapped to ISA with interrupts disabled; SETTLE=32 held a max-frame DMA
; open for longer than a 50 Hz system tick on real Sprinter hardware.
RTL_DMA_SETTLE		EQU 0

; Soft-reset support (skip the NE2000 board reset port at BASE+0x1F,
; see RTL_SOFT_RESET in memmap.inc).  Present in EVERY build, including
; UNETRTL.DLL -- a card whose reset port stalls the ISA cycle hangs the
; machine, so no consumer of this driver may be left without the escape.
; Room for it in the libman image was found by excluding driver entry
; points the DLL never calls (PROBE_ID, READ_PROM, PROBE_PRESENT and
; friends, all gated IFNDEF UNET_DLL), not by dropping the feature.
;
; RTL_NO_SOFT_RESET is an escape hatch for an image that genuinely runs
; out of room.  No build defines it: TELNET, the only one that ever did,
; moved its image one page down instead (see its header comment), which
; is the better fix whenever it is available.
	IFNDEF	RTL_NO_SOFT_RESET
	DEFINE	RTL_SOFT_RESET_SUPPORTED
	ENDIF

	MODULE RTL

; ------------------------------------------------------
; INIT_BASE: locate the chip, open the right ISA slot, set
; RTL_BASE_PTR to its window address.
;
; Two-stage strategy:
;  1. Try the env override "NET_RTL_HW" (canonical "S/#HHH";
;     written by NETCFG from net.cfg's RTL_HW= line, or
;     persisted by an earlier successful auto-scan).  If the
;     value parses cleanly AND the chip responds at that
;     slot/base, accept it -- no scan, no ISA churn.
;  2. Otherwise scan the 16 standard NE2000 jumperless bases
;     (0x200..0x3E0 step 0x20) on the currently-selected ISA
;     slot, then the other slot.  First responder wins, and
;     its discovered slot/base is written back to env so
;     subsequent utilities in the same DSS session take the
;     fast path.
;
; ISA must be CLOSED at entry (caller comes here before any
; chip activity).  On success ISA is left OPEN and ISA_SLOT
; reflects the chosen slot.  On failure ISA is CLOSED.
;
; Out: CF=0 -> RTL_BASE_PTR populated, IX = base, ISA OPEN.
;      CF=1 -> no chip on any slot/base, ISA CLOSED.
; Trashes A, BC, DE, HL, IX.
; ------------------------------------------------------
INIT_BASE
	; RTL_BASE_PTR lives in uninitialized BSS; clear it so the
	; helpers see a clean slate.
	LD	HL,0
	LD	(RTL_BASE_PTR),HL
	XOR	A
	LD	(RTL_RX_OVW_COUNT),A
	LD	(RTL_TX_FAIL_COUNT),A
	IFNDEF	UNET_DLL
	LD	(RTL_CHIP_KIND),A	; RTL_CHIP_UNKNOWN until RESET probes
	ENDIF
	LD	A,RCR_AB		; sane default until INIT_NORMAL runs
	LD	(RTL_RCR_SHADOW),A
	; A fresh process starts in the historical NE2000 layout.  The
	; environment override is applied after the card has been located.
	XOR	A
	CALL	SET_LAYOUT
	IFDEF	RTL_SOFT_RESET_SUPPORTED
	; Must happen here: DSS_ENVIRON is a DSS call and ISA is still
	; CLOSED at this point.
	CALL	READ_RESET_MODE
	ENDIF

	; Stage 1: env override.
	IFDEF RTL_DIAG_FIXED_BASE
	LD	A,1
	LD	(@ISA.ISA_SLOT),A
	LD	HL,ISA_BASE_A + 0x300
	LD	(RTL_BASE_PTR),HL
	CALL	@ISA.ISA_OPEN
	LD	IX,(RTL_BASE_PTR)
	CALL	PROBE_AT_IX
	JR	C,.FIXED_FAIL
.FIXED_OK
	CALL	@ISA.ISA_CLOSE
	CALL	READ_CARD_TYPE
	JR	C,.FIXED_TYPE_FAIL
	CALL	@ISA.ISA_OPEN
	OR	A
	RET
.FIXED_TYPE_FAIL
	; READ_CARD_TYPE leaves ISA closed and A carries BAD_TYPE.
	SCF
	RET
.FIXED_FAIL
	CALL	@ISA.ISA_CLOSE
	LD	A,RTL_INIT_NO_CHIP
	SCF
	RET
	ELSE
	CALL	TRY_ENV_OVERRIDE
	IFDEF	UNET_DLL
	; UNETRTL.DLL takes the env fast path only (image-budget reasons --
	; the auto-scan below and WRITE_ENV_HW are excluded the same way
	; PROBE_ID/READ_PROM/PROBE_PRESENT are, see their IFNDEF UNET_DLL
	; comments). CF here means NET_RTL_HW is missing, malformed, or the
	; chip did not respond at the pinned slot/base; the remedy is the
	; same in all three cases (run IFUP/NETCFG once to populate/refresh
	; the env), so F_NETINIT maps this to NERR_NONET rather than
	; NERR_HW. Every stand-alone utility keeps the full auto-scan.
	RET	C
	CALL	@ISA.ISA_CLOSE
	CALL	READ_CARD_TYPE
	RET	C
	JP	@ISA.ISA_OPEN
	ELSE
	JR	C,.SCAN_NEEDED
	CALL	@ISA.ISA_CLOSE
	CALL	READ_CARD_TYPE
	JR	C,.OVERRIDE_TYPE_BAD
	CALL	@ISA.ISA_OPEN
	OR	A
	RET
.OVERRIDE_TYPE_BAD
	SCF
	RET
.SCAN_NEEDED

	; Stage 2: auto-scan currently-selected slot, then the other.
	IFDEF RTL_NO_AUTOSCAN
	SCF
	RET
	ELSE
	CALL	@ISA.ISA_OPEN
	CALL	SCAN_BASES
	JR	NC,.SCAN_OK
	CALL	@ISA.ISA_CLOSE
	LD	A,(@ISA.ISA_SLOT)
	XOR	1
	LD	(@ISA.ISA_SLOT),A
	CALL	@ISA.ISA_OPEN
	CALL	SCAN_BASES
	JR	NC,.SCAN_OK
	CALL	@ISA.ISA_CLOSE
	SCF
	RET
.SCAN_OK
	; Persist S/#HHH to env so subsequent utilities in the same
	; DSS session take the fast path.  This may overwrite a
	; (wrong) net.cfg-supplied value -- the user has already
	; been warned by TRY_ENV_OVERRIDE; fixing net.cfg on disk
	; is their responsibility, but in-memory the session is
	; self-healing so each program doesn't need to re-scan.
	; WRITE_ENV_HW briefly closes/reopens ISA around the SETENV
	; call (DSS env data lives at 0xE400 which is in PAGE3, our
	; ISA window).
	CALL	WRITE_ENV_HW
	; Environment reads are DSS calls and therefore require the ISA
	; window to be closed.  Select the packet-RAM layout before any
	; caller can initialize the chip.
	CALL	@ISA.ISA_CLOSE
	CALL	READ_CARD_TYPE
	JR	C,.SCAN_TYPE_BAD
	CALL	@ISA.ISA_OPEN
	OR	A
	RET
.SCAN_TYPE_BAD
	; READ_CARD_TYPE already left the window closed.
	SCF
	RET
	ENDIF
	ENDIF
	ENDIF

; ------------------------------------------------------
; SET_LAYOUT: select the packet-RAM layout for subsequent driver calls.
; In: A = RTL_LAYOUT_NE2000 or RTL_LAYOUT_NE1000.
; Out: CF=0; preserves BC, DE, HL, IX.
; ------------------------------------------------------
SET_LAYOUT
	CP	RTL_LAYOUT_NE1000
	JR	Z,.NE1000
	XOR	A
	LD	(RTL_CARD_FLAGS),A
	LD	A,RTL_RAM_BASE_NE2000
	JR	.DONE
.NE1000
	LD	A,RTL_LAYOUT_FLAG_NE1000
	LD	(RTL_CARD_FLAGS),A
	LD	A,RTL_RAM_BASE_NE1000
.DONE
	LD	(RTL_TPSR_PAGE),A
	ADD	A,RTL_TX_PAGES
	LD	(RTL_PSTART_PAGE),A
	ADD	A,RTL_RX_PAGES
	LD	(RTL_PSTOP_PAGE),A
	OR	A
	RET

; ------------------------------------------------------
; READ_CARD_TYPE: read the canonical NET_RTL_TYPE environment value.
; Missing/empty means legacy NE2000.  Invalid values return CF=1,A=2.
; ISA must be closed because this routine calls DSS ENVIRON.
; ------------------------------------------------------
READ_CARD_TYPE
	IFDEF UNET_DLL
	; The DLL already links NETENV.GET_RAW.  Reuse it instead of carrying
	; a second DSS ENVIRON wrapper; NETCFG stores this value canonically.
	LD	HL,N_RTL_TYPE
	CALL	@NETENV.GET_RAW
	JR	C,.DEFAULT
	ELSE
	LD	HL,N_RTL_TYPE
	LD	DE,NETENV_VAL_BUF
	LD	B,ENV_GET
	LD	C,DSS_ENVIRON
	RST	DSS
	OR	A
	JR	Z,.DEFAULT
	LD	HL,NETENV_VAL_BUF
	LD	A,(HL)
	OR	A
	JR	Z,.DEFAULT
	ENDIF
	; Compare complete canonical strings, including the terminator.
	LD	DE,TYPE_NE1000
	CALL	.MATCH
	JR	Z,.SET1000
	LD	HL,NETENV_VAL_BUF
	LD	DE,TYPE_NE2000
	CALL	.MATCH
	JR	Z,.SET2000
	LD	A,RTL_INIT_BAD_TYPE
	SCF
	RET
.SET1000
	LD	A,RTL_LAYOUT_NE1000
	JR	.SET_TYPE
.SET2000
	LD	A,RTL_LAYOUT_NE2000
.SET_TYPE
	CALL	SET_LAYOUT
	LD	HL,RTL_CARD_FLAGS
	SET	7,(HL)
	XOR	A
	RET
.DEFAULT
	XOR	A
	RET
.MATCH
	; HL source, DE canonical string. Z iff strings are identical.
.ML
	LD	A,(HL)
	LD	C,A
	LD	A,(DE)
	CP	C
	RET	NZ
	OR	A
	RET	Z
	INC	HL
	INC	DE
	JR	.ML

N_RTL_TYPE	DB "NET_RTL_TYPE",0
TYPE_NE1000	DB "NE1000",0
TYPE_NE2000	DB "NE2000",0

; Helper: walk SCAN_TABLE, set RTL_BASE_PTR to first hit.
; Out: CF=0 + IX = base on hit; CF=1 if nothing responds.
;
; Excluded from UNETRTL.DLL (image budget): only reachable from
; Stage 2 above, which the DLL does not compile.
	IFNDEF	UNET_DLL
	IFNDEF RTL_DIAG_FIXED_BASE
	IFNDEF RTL_NO_AUTOSCAN
SCAN_BASES
	LD	HL,SCAN_TABLE
.SLP
	LD	E,(HL)
	INC	HL
	LD	D,(HL)
	INC	HL
	LD	A,D
	OR	E
	JR	Z,.SNONE
	PUSH	HL			; save table cursor
	LD	H,D
	LD	L,E
	PUSH	HL
	POP	IX
	CALL	PROBE_AT_IX
	POP	HL			; restore table cursor
	JR	C,.SLP
	; A floating or mirrored ISA window can pass the register R/W test
	; above, so the AUTO-SCAN additionally demands the Realtek 8019 ID.
	; An explicitly pinned base
	; (TRY_ENV_OVERRIDE) deliberately skips this check: the user has
	; already said WHERE the card is, so there is no address to guess
	; wrong, and requiring the Realtek signature there would lock out
	; every other NE2000-compatible clone -- a UMC UM9003AF, say, can
	; never produce 0x50/0x70.  It also matches this kit's own stated
	; policy that the signature is a sanity check, not a hard gate
	; (NICINFO downgrades a mismatch to a warning).
	;
	; Page 0 is still selected: .ONE_PASS wrote CR_PAGE0_STOP and only
	; touched BNRY/TPSR after that, so no CR write (and no write
	; recovery delay) is needed here -- these are two plain reads.
	PUSH	HL			; table cursor
	PUSH	IX
	POP	HL
	LD	DE,RTL_ID0_OFF
	ADD	HL,DE
	LD	A,(HL)
	CP	RTL_ID0_VAL
	JR	NZ,.ID_DONE
	INC	HL
	LD	A,(HL)
	CP	RTL_ID1_VAL
.ID_DONE
	JR	NZ,.ID_REJECT
	POP	HL			; discard table cursor, preserve IX
	; Hit: IX still = window addr.
	PUSH	IX
	POP	HL
	LD	(RTL_BASE_PTR),HL
	OR	A
	RET
.ID_REJECT
	POP	HL
	JR	.SLP
.SNONE
	SCF
	RET
	ENDIF
	ENDIF

; Standard NE2000 jumperless I/O bases (in ISA window
; 0xC000..0xFFFF).  Sentinel = DW 0.
	IFNDEF RTL_DIAG_FIXED_BASE
	IFNDEF RTL_NO_AUTOSCAN
SCAN_TABLE
	DW ISA_BASE_A + 0x200
	DW ISA_BASE_A + 0x220
	DW ISA_BASE_A + 0x240
	DW ISA_BASE_A + 0x260
	DW ISA_BASE_A + 0x280
	DW ISA_BASE_A + 0x2A0
	DW ISA_BASE_A + 0x2C0
	DW ISA_BASE_A + 0x2E0
	DW ISA_BASE_A + 0x300
	DW ISA_BASE_A + 0x320
	DW ISA_BASE_A + 0x340
	DW ISA_BASE_A + 0x360
	DW ISA_BASE_A + 0x380
	DW ISA_BASE_A + 0x3A0
	DW ISA_BASE_A + 0x3C0
	DW ISA_BASE_A + 0x3E0
	DW 0
	ENDIF
	ENDIF
	ENDIF


; ------------------------------------------------------
; TRY_ENV_OVERRIDE: parse N_NET_RTL_HW (if set) into a slot
; and an I/O base, configure ISA, and probe.
; Pre-condition: ISA closed at entry.
;   Out: CF=0 -> env valid AND chip responded; ISA OPEN,
;                @ISA.ISA_SLOT and RTL_BASE_PTR populated.
;        CF=1 -> env missing/malformed/no-response; ISA CLOSED,
;                RTL_BASE_PTR cleared, ISA_SLOT untouched.
; Trashes A, BC, DE, HL, IX.
; Uses NETENV_VAL_BUF as the GETENV destination (always
; defined in memmap.inc; safe to reference here without
; pulling in netenv_lib).
; ------------------------------------------------------
	IFNDEF RTL_DIAG_FIXED_BASE
TRY_ENV_OVERRIDE
	LD	HL,N_RTL_HW
	IFDEF UNET_DLL
	CALL	@NETENV.GET_RAW
	JR	C,.SILENT
	ELSE
	LD	DE,NETENV_VAL_BUF
	LD	B,ENV_GET
	LD	C,DSS_ENVIRON
	RST	DSS
	OR	A			; A=0xFF found, 0 not
	JR	Z,.SILENT		; env not set: silent fallback
	LD	HL,NETENV_VAL_BUF
	LD	A,(HL)
	OR	A
	JR	Z,.SILENT		; "found" but value empty
	ENDIF
	CALL	PARSE_HW_VALUE		; A=slot, DE=addr on success
	JR	C,.WARN			; malformed
	; Configure ISA + RTL_BASE_PTR from parsed value.
	LD	(@ISA.ISA_SLOT),A
	LD	HL,ISA_BASE_A
	ADD	HL,DE
	LD	(RTL_BASE_PTR),HL
	PUSH	HL
	POP	IX
	CALL	@ISA.ISA_OPEN
	; Explicit pin: accept any responding NE2000 core, Realtek ID or
	; not.  Only .SCAN_BASES adds CHECK_RTL_ID (rationale there).
	CALL	PROBE_AT_IX
	JR	C,.PROBE_NO
	OR	A
	RET
.PROBE_NO
	CALL	@ISA.ISA_CLOSE
.WARN
	; Env had a value but either parsing failed or no chip
	; responded.  Print a warning so the user notices the
	; net.cfg setting was bypassed, then fall through to the
	; auto-scan path.  ISA is CLOSED here either way.
	LD	HL,0
	LD	(RTL_BASE_PTR),HL
	IFNDEF	LIB_NO_CONSOLE
	LD	HL,MSG_HW_FALLBACK_PRE
	LD	C,DSS_PCHARS
	RST	DSS
	LD	HL,NETENV_VAL_BUF
	LD	C,DSS_PCHARS
	RST	DSS
	LD	HL,MSG_HW_FALLBACK_POST
	LD	C,DSS_PCHARS
	RST	DSS
	ENDIF
.SILENT
	SCF
	RET

	IFNDEF	LIB_NO_CONSOLE
MSG_HW_FALLBACK_PRE	DB "[W] NET_RTL_HW=",0
MSG_HW_FALLBACK_POST	DB " not usable, auto-scanning.",13,10,0
	ENDIF


; ------------------------------------------------------
; PARSE_HW_VALUE: ASCIIZ at HL holds "S/N", "S/#N",
; "S/0xN" or "S/0XN".  S in {0,1}; N is 1..3 hex digits
; in {0x200..0x3E0 step 0x20}.
;   Out: CF=0 -> A = slot, DE = I/O address.
;        CF=1 -> malformed.
; Trashes A, BC, DE, HL.
; ------------------------------------------------------
PARSE_HW_VALUE
	LD	A,(HL)
	SUB	'0'
	CP	2
	JR	NC,.BAD
	LD	(.SLOT),A
	INC	HL
	IFDEF RTL_CANONICAL_HW_PARSER
	; NETCFG/IFUP publish one canonical form, S/#HHH.  Keeping the DLL
	; parser to that contract recovers scarce libman image bytes; stand-alone
	; tools retain the permissive parser below for hand-written values.
	LD	A,(HL)
	CP	'/'
	JR	NZ,.BAD
	INC	HL
	LD	A,(HL)
	CP	'#'
	JR	NZ,.BAD
	INC	HL
	LD	A,(HL)
	SUB	'0'
	CP	2
	JR	C,.BAD
	CP	4
	JR	NC,.BAD
	LD	D,A
	INC	HL
	LD	A,(HL)
	CALL	@UTIL.PARSE_HEX_NIBBLE
	JR	C,.BAD
	BIT	0,A
	JR	NZ,.BAD
	RLCA
	RLCA
	RLCA
	RLCA
	LD	E,A
	INC	HL
	LD	A,(HL)
	CP	'0'
	JR	NZ,.BAD
	INC	HL
	LD	A,(HL)
	OR	A
	JR	NZ,.BAD
	LD	A,C
	OR	A
	RET
	ELSE
	LD	A,(HL)
	CP	'/'
	JR	NZ,.BAD
	INC	HL
	LD	A,(HL)
	CP	'#'
	JR	NZ,.NH
	INC	HL
	JR	.HEX
.NH
	CP	'0'
	JR	NZ,.HEX
	; '0' could be "0x"/"0X" prefix or a leading-zero hex digit.
	PUSH	HL
	INC	HL
	LD	A,(HL)
	CP	'x'
	JR	Z,.PFX
	CP	'X'
	JR	Z,.PFX
	POP	HL
	JR	.HEX
.PFX
	INC	HL
	POP	DE			; discard saved
.HEX
	LD	DE,0
	LD	B,3
.HLP
	LD	A,(HL)
	CALL	@UTIL.PARSE_HEX_NIBBLE
	JR	C,.HEND
	LD	C,A
	EX	DE,HL
	ADD	HL,HL
	ADD	HL,HL
	ADD	HL,HL
	ADD	HL,HL
	LD	A,L
	OR	C
	LD	L,A
	EX	DE,HL
	INC	HL
	DJNZ	.HLP
.HEND
	; Validate range and 0x20 alignment.
	LD	A,D
	CP	2
	JR	C,.BAD
	CP	4
	JR	NC,.BAD
	LD	A,E
	AND	0x1F
	JR	NZ,.BAD
	LD	A,(.SLOT)
	OR	A			; CF=0
	RET
	ENDIF
.BAD
	SCF
	RET
.SLOT		DB 0


; ------------------------------------------------------
; WRITE_ENV_HW: format the current slot/base as
; "NET_RTL_HW=S/#HHH\0" and SETENV.  ISA must be OPEN at
; entry; we briefly close it for the SETENV call (DSS env
; storage lives at 0xE400 which is in PAGE3) and reopen.
; CF and any DSS error are silently absorbed -- the override
; is best-effort persistence, not load-bearing.
; Trashes A, BC, DE, HL.
;
; Excluded from UNETRTL.DLL (image budget): only reachable from
; the auto-scan path in INIT_BASE, which the DLL does not compile.
; ------------------------------------------------------
	IFNDEF	UNET_DLL
WRITE_ENV_HW
	CALL	@ISA.ISA_CLOSE
	; Build "NET_RTL_HW=S/#HHH\0" in NETENV_VAL_BUF (reused).
	LD	HL,N_RTL_HW
	LD	DE,NETENV_VAL_BUF
.CN
	LD	A,(HL)
	LD	(DE),A
	INC	HL
	INC	DE
	OR	A
	JR	NZ,.CN
	DEC	DE			; back to NUL
	LD	A,'='
	LD	(DE),A
	INC	DE
	LD	A,(@ISA.ISA_SLOT)
	ADD	A,'0'
	LD	(DE),A
	INC	DE
	LD	A,'/'
	LD	(DE),A
	INC	DE
	LD	A,'#'
	LD	(DE),A
	INC	DE
	; Address = (RTL_BASE_PTR - ISA_BASE_A); 12 valid bits,
	; printed as 3 uppercase hex digits.
	LD	HL,(RTL_BASE_PTR)
	LD	A,H
	SUB	HIGH ISA_BASE_A
	AND	0x0F
	CALL	.NIB
	LD	(DE),A
	INC	DE
	LD	A,L
	RRCA
	RRCA
	RRCA
	RRCA
	AND	0x0F
	CALL	.NIB
	LD	(DE),A
	INC	DE
	LD	A,L
	AND	0x0F
	CALL	.NIB
	LD	(DE),A
	INC	DE
	XOR	A
	LD	(DE),A
	; SETENV.
	LD	HL,NETENV_VAL_BUF
	LD	B,ENV_SET
	LD	C,DSS_ENVIRON
	RST	DSS
	JP	@ISA.ISA_OPEN

.NIB
	CP	10
	JR	C,.D9
	ADD	A,'A' - 10
	RET
.D9
	ADD	A,'0'
	RET
	ENDIF


N_RTL_HW	DB "NET_RTL_HW",0
	ENDIF

	IFDEF	RTL_SOFT_RESET_SUPPORTED
; ------------------------------------------------------
; READ_RESET_MODE: set RTL_SOFT_RESET from env NET_RTL_RESET
; (written by NETCFG from net.cfg's RTL_RESET= line).  A value
; starting with 'S'/'s' forces the soft path; any other non-empty
; value forces the standard NE2000 board reset; an absent or empty
; variable selects AUTO, which RESET resolves from the chip ID.
;
; AUTO is the default because getting this wrong is not symmetric: a
; hard reset on a clone that stalls BASE+0x1F kills the machine with
; no diagnostic, while a soft reset on a genuine Realtek only skips a
; cleaner starting state that INIT_NORMAL re-establishes anyway.
;
; UNETRTL.DLL has no room for the ID probe (8 bytes of image budget
; left), so it defaults to SOFT instead of AUTO -- same safe direction,
; and NETCFG normally publishes an explicit mode before any DLL
; consumer runs.
; ISA must be CLOSED (this issues a DSS call).
; Trashes A, BC, DE, HL.
; ------------------------------------------------------
	IFDEF	UNET_DLL
RESET_MODE_DEFAULT	EQU RTL_RESET_SOFT
	ELSE
RESET_MODE_DEFAULT	EQU RTL_RESET_AUTO
	ENDIF

READ_RESET_MODE
	LD	A,RESET_MODE_DEFAULT
	LD	(RTL_SOFT_RESET),A
	LD	HL,N_RTL_RESET
	IFDEF UNET_DLL
	CALL	@NETENV.GET_RAW
	RET	C
	LD	A,(HL)
	ELSE
	LD	DE,NETENV_VAL_BUF
	LD	B,ENV_GET
	LD	C,DSS_ENVIRON
	RST	DSS
	OR	A			; A=0xFF found, 0 not
	RET	Z			; not set -> keep the default
	LD	A,(NETENV_VAL_BUF)
	ENDIF
	AND	0xDF			; crude upcase; 0 stays 0
	RET	Z			; set but empty -> keep the default
	; 'S' forces SOFT; anything else forces the board reset.  The
	; latter is the escape hatch for a clone that genuinely needs the
	; pulse but cannot report the Realtek ID -- RTL_RESET=HARD.
	CP	'S'
	LD	A,RTL_RESET_SOFT
	JR	Z,.STORE
	LD	A,RTL_RESET_HARD
.STORE
	LD	(RTL_SOFT_RESET),A
	IFNDEF	LIB_NO_CONSOLE
	; Only the explicit soft mode announces itself here.  AUTO is not
	; decided yet -- RESET resolves it against the chip ID, and the
	; app reports the outcome afterwards (see NETCFG's [W03]).
	RET	NZ
	LD	HL,MSG_SOFT_RESET
	LD	C,DSS_PCHARS
	RST	DSS
	ENDIF
	RET

N_RTL_RESET	DB "NET_RTL_RESET",0
	IFNDEF	LIB_NO_CONSOLE
MSG_SOFT_RESET	DB "[W02] soft reset: port 1F skipped.",13,10,0
	ENDIF
	ENDIF


; ------------------------------------------------------
; PROBE_AT_IX: presence test at chip window address in IX.
; HL-based addressing for compatibility with MAME's Sprinter
; ISA emulation (which appeared to mishandle some IX+d
; chip-register accesses in v3.06; see followup #25).
;
; Out: CF=0 chip responds; CF=1 absent.
; Trashes A, BC, DE, HL.  IX preserved.
; ------------------------------------------------------
PROBE_AT_IX
	; Retry the R/W test a few times.  On a cold real RTL8019AS the
	; very first ISA accesses can return stale/floating data (and a
	; read-back issued immediately after a write may sample before
	; the bus settles), so a single pass produced false "absent"
	; results on hardware while MAME -- which makes registers R/W
	; instantly -- always passed.  Each pass inserts a short
	; settling delay before the read-back; a single good pass is
	; enough to declare the chip present.  See followup: cold probe.
	LD	B,RTL_PROBE_TRIES
.ATTEMPT
	PUSH	BC
	CALL	.ONE_PASS
	POP	BC
	RET	NC			; chip responded
	DJNZ	.ATTEMPT
	SCF				; all attempts failed -> absent
	RET

.ONE_PASS
	PUSH	IX
	POP	HL			; HL = base
	; CR (offset 0x00).
	LD	(HL),CR_PAGE0_STOP
	; BNRY (offset 0x03).
	PUSH	HL
	LD	DE,RTL_BNRY_OFF
	ADD	HL,DE
	IFNDEF	UNET_DLL
	CALL	.SETTLE			; write-to-write recovery, see below
	ENDIF
	LD	(HL),0xAA
	; TPSR (offset 0x04).
	INC	HL
	IFNDEF	UNET_DLL
	CALL	.SETTLE
	ENDIF
	LD	(HL),0x55
	; Read BNRY back (after a settling delay).
	DEC	HL
	CALL	.SETTLE
	LD	A,(HL)
	CP	0xAA
	JR	NZ,.MISS
	; Round 2: invert.
	LD	(HL),0x55
	INC	HL
	IFNDEF	UNET_DLL
	CALL	.SETTLE
	ENDIF
	LD	(HL),0xAA
	DEC	HL
	CALL	.SETTLE
	LD	A,(HL)
	POP	HL
	CP	0x55
	JR	NZ,.MISS_NOPOP
	OR	A
	RET
.MISS
	POP	HL
.MISS_NOPOP
	SCF
	RET

; Short ISA-settling busy-wait.  No DSS calls -- safe with the ISA
; window open.  Preserves every register the probe relies on.
;
; Also inserted BETWEEN consecutive writes above (non-DLL builds).  The
; vendor DOS driver for the UMC UM9003AF puts three `in al,61h` bus
; cycles between every pair of register writes, and LANSET.EXE carries a
; /T=rate knob "on un-stable machines" whose history records the I/O
; timing being tripled "for some critical machines".  A clone that needs
; that recovery time swallows the second of two back-to-back writes,
; which reads exactly like a dead write path.  Costs a few microseconds
; on a probe that runs once.
.SETTLE
	PUSH	BC
	LD	B,RTL_PROBE_SETTLE
.SD
	DJNZ	.SD
	POP	BC
	RET

; ------------------------------------------------------
; PROBE_PRESENT: legacy public name, equivalent to
; PROBE_AT_IX with the current RTL_BASE_PTR.  Apps that
; pre-date INIT_BASE may still call this.
; Out: CF=0 chip responds; CF=1 absent.
; ------------------------------------------------------
; Excluded from UNETRTL.DLL: the libman image has no room to spare
; and the DLL never calls it.  Still part of the kit's public driver
; surface for .EXE consumers.
	IFNDEF	UNET_DLL
PROBE_PRESENT
	LD	HL,(RTL_BASE_PTR)
	PUSH	HL
	POP	IX
	JP	PROBE_AT_IX
	ENDIF



; ------------------------------------------------------
; Full NE2000-style reset:
;   tmp = (RESET); (RESET) = tmp; delay 2 ms;
;   tmp = (RESET); wait ISR.RST = 1; (ISR) = 0xFF.
; Out: CF=0 OK, CF=1 timeout.
; Trashes A, BC, DE, HL.
; HL-based addressing (rather than IX+d) -- required because
; MAME's Sprinter ISA emulation v3.06 mishandles IX-relative
; chip register access for the RTL8019AS reset port (the read
; that should trigger device_reset() does not always reach
; isa_r()).  See followup #25.
; ------------------------------------------------------
RESET
	IFDEF	RTL_SOFT_RESET_SUPPORTED
	LD	A,(RTL_SOFT_RESET)
	IFDEF	UNET_DLL
	; Two states in this image: SOFT (the default here) or a forced
	; HARD.  There is no room for the ID probe that resolves AUTO --
	; see READ_RESET_MODE.
	OR	A
	JR	NZ,.SOFT
	ELSE
	; Identify the chip on every reset, whatever the reset policy is.
	; AUTO needs the answer to decide about BASE+0x1F, and the TX path
	; needs it to decide whether page 3 exists at all -- and a user who
	; forces RTL_RESET=SOFT on a genuine Realtek must not lose the
	; page-3 PHY diagnostics as a side effect.  IS_REALTEK only stops
	; the core and reads two page-0 registers; it never touches the
	; board reset port, so it is safe on the clones that stall there.
	PUSH	AF
	CALL	IS_REALTEK		; records RTL_CHIP_KIND
	POP	AF
	DEC	A
	JR	Z,.SOFT			; RTL_RESET_SOFT: forced
	DEC	A
	JR	NZ,.HARD		; RTL_RESET_HARD: forced
	; RTL_RESET_AUTO.  Reading BASE+0x1F is safe on a genuine Realtek
	; RTL8019AS and fatal on a clone that stalls the ISA cycle there
	; (a UMC UM9003AF, for one), so require the chip to identify
	; itself before going anywhere near that port.  Resolve once and
	; write the answer back: later RESET calls skip the probe, and
	; NICINFO/NETCFG can report which path the card actually took.
	LD	A,(RTL_CHIP_KIND)
	CP	RTL_CHIP_REALTEK
	LD	A,RTL_RESET_SOFT
	JR	NZ,.AUTO_SOFT
	LD	A,RTL_RESET_HARD
	LD	(RTL_SOFT_RESET),A
	JR	.HARD
.AUTO_SOFT
	LD	(RTL_SOFT_RESET),A
	JR	.SOFT
.HARD
	ENDIF
	ENDIF
	LD	HL,(RTL_BASE_PTR)
	LD	DE,RTL_RESET_OFF
	ADD	HL,DE			; HL = RESET port addr
	LD	A,(HL)			; read RESET (release in MAME -> device_reset)
	LD	(HL),A			; write back (no-op on MAME)
	; MMU3 must not remain mapped to ISA across millisecond delays.
	; RESET is a public primitive that enters/exits with ISA open, so
	; briefly close it for pacing and reopen before the second access.
	CALL	@ISA.ISA_CLOSE
	CALL	UTIL.DELAY_2MS
	CALL	@ISA.ISA_OPEN
	LD	HL,(RTL_BASE_PTR)
	LD	DE,RTL_RESET_OFF
	ADD	HL,DE
	LD	A,(HL)			; read RESET again -> device_reset
	; Switch HL to ISR.
	LD	HL,(RTL_BASE_PTR)
	LD	DE,RTL_ISR_OFF
	ADD	HL,DE			; HL = ISR
	LD	BC,RTL_RESET_LOOPS
.WAIT
	LD	A,(HL)
	AND	ISR_RST
	JR	NZ,.OK
	DEC	BC
	LD	A,B
	OR	C
	JR	NZ,.WAIT
	SCF
	RET
.OK
	LD	A,0xFF
	LD	(HL),A
	OR	A
	RET

	IFDEF	RTL_SOFT_RESET_SUPPORTED
; Soft reset: never touch BASE+0x1F.  Stop the core through CR,
; give it the same 2 ms to retire whatever it was doing, then
; clear ISR.  INIT_NORMAL / INIT_LOOPBACK program every remaining
; register from scratch, so the board-level reset pulse is not
; needed to reach a defined state -- it only guarantees a cleaner
; starting point.  Cannot fail, hence the unconditional CF=0.
.SOFT
	LD	HL,(RTL_BASE_PTR)
	LD	(HL),CR_PAGE0_STOP
	CALL	@ISA.ISA_CLOSE
	CALL	UTIL.DELAY_2MS
	CALL	@ISA.ISA_OPEN
	LD	HL,(RTL_BASE_PTR)
	LD	DE,RTL_ISR_OFF
	ADD	HL,DE
	LD	(HL),0xFF
	OR	A
	RET
	ENDIF


	IFNDEF	UNET_DLL
; ------------------------------------------------------
; IS_REALTEK: does the chip at RTL_BASE_PTR identify as a genuine
; Realtek RTL8019AS?  Page-0 8019ID0/ID1 must read 'P','p'.
;
; This is deliberately NOT the same test as PROBE_ID: that one is a
; diagnostic that leaves the raw bytes behind for NICINFO to print and
; starts the core (CR_PAGE0_START).  Here the chip is about to be
; reset, so stop it instead, and answer only the one question RESET
; needs -- may the board reset port at BASE+0x1F be touched at all.
;
; A clone that answers anything else gets the soft path.  So does a
; chip whose ID read comes back garbled, which is the right way round:
; a missed ID costs a cleaner reset, a wrong "yes" costs the machine.
;
; ISA must be OPEN.  Out: CF=0 Realtek, CF=1 anything else.
; Trashes A, BC, DE, HL.  IX preserved.
; ------------------------------------------------------
IS_REALTEK
	LD	A,RTL_CHIP_CLONE	; assume clone until both ID bytes match
	LD	(RTL_CHIP_KIND),A
	LD	HL,(RTL_BASE_PTR)
	LD	(HL),CR_PAGE0_STOP
	LD	DE,RTL_ID0_OFF
	ADD	HL,DE
	; Same write-to-read recovery the presence probe needs on a cold
	; clone; a value sampled before the bus settles must not be
	; allowed to read as the Realtek signature by accident.
	CALL	PROBE_AT_IX.SETTLE
	LD	A,(HL)
	CP	RTL_ID0_VAL
	JR	NZ,.NO
	INC	HL
	LD	A,(HL)
	CP	RTL_ID1_VAL
	JR	NZ,.NO
	LD	A,RTL_CHIP_REALTEK
	LD	(RTL_CHIP_KIND),A
	OR	A			; CF=0
	RET
.NO
	SCF
	RET
	ENDIF


; ------------------------------------------------------
; PROBE_ID: read 8019ID0/8019ID1.  Side effect: stores raw
; bytes in ID0_RAW / ID1_RAW.  Out: CF=0 if both 'P','p',
; A=0 on match; otherwise CF=1, A != 0.
; ------------------------------------------------------
; Excluded from UNETRTL.DLL (image budget): the DLL takes its MAC
; from the environment and never inspects the chip ID.
	IFNDEF	UNET_DLL
PROBE_ID
	LD	IX,(RTL_BASE_PTR)
	LD	(IX+RTL_CR_OFF),CR_PAGE0_START
	LD	A,(IX+RTL_ID0_OFF)
	LD	(ID0_RAW),A
	CP	RTL_ID0_VAL
	JR	NZ,.MISS
	LD	A,(IX+RTL_ID1_OFF)
	LD	(ID1_RAW),A
	CP	RTL_ID1_VAL
	JR	NZ,.MISS
	XOR	A
	RET
.MISS
	LD	A,(IX+RTL_ID1_OFF)
	LD	(ID1_RAW),A
	OR	0xFF
	SCF
	RET

ID0_RAW		DB 0
ID1_RAW		DB 0
	ENDIF



; ------------------------------------------------------
; SNAPSHOT_REGS: capture diagnostic registers in fixed order.
; ------------------------------------------------------
	IFNDEF UNET_DLL
SNAPSHOT_REGS
	LD	IX,(RTL_BASE_PTR)
	; Page 0 readable state.
	LD	(IX+RTL_CR_OFF),CR_PAGE0_START
	LD	A,(IX+RTL_CR_OFF)
	LD	(REG_SNAPSHOT+0),A
	LD	A,(IX+RTL_ISR_OFF)
	LD	(REG_SNAPSHOT+1),A
	LD	A,(IX+RTL_BNRY_OFF)
	LD	(REG_SNAPSHOT+8),A
	; Page 1 read (CURR).  Page selects keep STA: this runs mid-session
	; after a timeout, and an STP write takes the chip offline -- it
	; aborts a frame being received and, on strict DP8390 clones, the
	; STP->STA edge is a receiver restart, not a harmless page switch.
	LD	(IX+RTL_CR_OFF),CR_PAGE1_START
	LD	A,(IX+RTL_CURR_OFF)
	LD	(REG_SNAPSHOT+9),A
	; Page 2 provides the actual readable values for the page-0
	; write-side configuration registers.  Read hardware, not software
	; shadows, so a lost/corrupt write remains visible in diagnostics.
	LD	(IX+RTL_CR_OFF),CR_PAGE2_START
	LD	A,(IX+RTL_DCR_OFF)
	LD	(REG_SNAPSHOT+2),A
	LD	A,(IX+RTL_RCR_OFF)
	LD	(REG_SNAPSHOT+3),A
	LD	A,(IX+RTL_TCR_OFF)
	LD	(REG_SNAPSHOT+4),A
	LD	A,(IX+RTL_IMR_OFF)
	LD	(REG_SNAPSHOT+5),A
	LD	A,(IX+RTL_PSTART_OFF)
	LD	(REG_SNAPSHOT+6),A
	LD	A,(IX+RTL_PSTOP_OFF)
	LD	(REG_SNAPSHOT+7),A
	; Restore CR to page 0 + STA.
	LD	(IX+RTL_CR_OFF),CR_PAGE0_START
	RET

REG_SNAPSHOT	EQU RTL_REG_SNAPSHOT	; 10 bytes in runtime BSS
REG_SNAPSHOT_LEN EQU 10
	ENDIF

	IFDEF USE_RTL_SNAPSHOT_TALLY
; ------------------------------------------------------
; SNAPSHOT_TALLY: capture the three error tally counters
; plus RSR, then clear the ISR.CNT latch.
;
; Why this exists: a frame rejected by the receiver (bad
; CRC, bad alignment) or dropped for want of ring space is
; discarded WITHOUT advancing CURR, so it leaves no trace
; anywhere the driver can see -- a wait loop just reports
; "nothing arrived".  These counters are the only evidence
; that distinguishes "the peer never answered" from "the
; answer arrived and the NIC threw it away".
;
; The counters are CLEARED BY READING, so consecutive calls
; yield a per-interval delta rather than a run total; a
; caller that samples once per operation can attribute the
; errors to that operation.  ISR.CNT is cleared with them
; (write-1-to-clear, other latched bits unaffected) so the
; next overflow is meaningful too -- in particular the OVW
; latch survives, which RING_HAS_PACKET's drain-first
; recovery contract depends on.
;
; RSR is the status of the LAST STORED frame, not a counter:
; it is only meaningful when something was received, and it
; is not cleared by reading.
;
; Not every DP8390 clone implements the tallies.  A UMC
; UM9003AF answers 0x7F to all three no matter what, which
; reads as a wire damaging every frame; NICREG [G3] shows
; four identical reads in a row where a real counter would
; have cleared itself after the first.  The fifth byte is
; that verdict, so the caller can say "not implemented"
; instead of printing a fabricated error rate.
;
; In:  HL = 5-byte destination (CNTR0, CNTR1, CNTR2, RSR,
;      tally-not-implemented flag).
;      ISA window OPEN, as for every other driver primitive.
; Out: HL advanced past the 5 bytes.  Trashes A, IX.
; ------------------------------------------------------
SNAPSHOT_TALLY
	LD	IX,(RTL_BASE_PTR)
	LD	(IX+RTL_CR_OFF),CR_PAGE0_START
	PUSH	BC
	LD	A,(IX+RTL_CNTR0_OFF)
	LD	(HL),A
	LD	C,A			; kept for the read-to-clear probe
	INC	HL
	LD	A,(IX+RTL_CNTR1_OFF)
	LD	(HL),A
	INC	HL
	LD	A,(IX+RTL_CNTR2_OFF)
	LD	(HL),A
	INC	HL
	LD	A,(IX+RTL_RSR_OFF)
	LD	(HL),A
	INC	HL
	; The read above cleared CNTR0, so a second read must come back
	; 0.  The same non-zero value twice means the register is not a
	; counter at all: a real one would have to tick again and land
	; on exactly the value it just reported.
	LD	A,(IX+RTL_CNTR0_OFF)
	CP	C
	LD	B,0
	JR	NZ,.REAL
	OR	A
	JR	Z,.REAL
	INC	B
.REAL
	LD	(HL),B
	INC	HL
	POP	BC
	LD	(IX+RTL_ISR_OFF),ISR_CNT	; write-1-to-clear, CNT only
	RET
	ENDIF


; ------------------------------------------------------
; DMA_READ: remote DMA read of BC bytes from packet-RAM
; address DE into memory at HL.
; Out: CF=0 OK, CF=1 RDC timeout.
; Trashes A,BC,DE,HL.
; ------------------------------------------------------
DMA_READ
	LD	IX,(RTL_BASE_PTR)
	LD	(IX+RTL_CR_OFF),CR_PAGE0_START | CR_RD2
	LD	(IX+RTL_ISR_OFF),ISR_RDC
	LD	(IX+RTL_RBCR0_OFF),C
	LD	(IX+RTL_RBCR1_OFF),B
	LD	(IX+RTL_RSAR0_OFF),E
	LD	(IX+RTL_RSAR1_OFF),D
	LD	(IX+RTL_CR_OFF),CR_DMA_READ
	IF RTL_DMA_SETTLE > 0
	; Paced fallback loop, selected at assembly time for bring-up
	; experiments on marginal hardware (RTL_DMA_SETTLE > 0).
	CALL	DMA_SETTLE		; let the chip prefetch the first FIFO byte
.LOOP
	CALL	DMA_SETTLE		; let the FIFO present the next byte
	LD	A,(IX+RTL_DATA_OFF)
	LD	(HL),A
	INC	HL
	DEC	BC
	LD	A,B
	OR	C
	JR	NZ,.LOOP
	ELSE
	; Fast path: ~22 T/byte vs ~85 T/byte for the paced loop.  The
	; data port sits at one fixed address, so read it through DE
	; (7 T) instead of (IX+d) (19 T), move 8 bytes per DJNZ pass,
	; then finish with a 0..7-byte tail.  The 8-group count is kept
	; in one register: valid for transfers up to 2047 bytes -- every
	; caller stays <= 1536 (max Ethernet frame / NICRAM test size).
	LD	A,C
	AND	7
	LD	(.TAILN + 1),A		; self-mod: tail length 0..7
	SRL	B
	RR	C
	SRL	B
	RR	C
	SRL	B
	RR	C			; C = 8-byte group count
	PUSH	HL
	LD	HL,(RTL_BASE_PTR)
	LD	DE,RTL_DATA_OFF
	ADD	HL,DE
	EX	DE,HL			; DE = data port address
	POP	HL
	LD	A,C
	OR	A
	JR	Z,.TAILN
	LD	B,C
.LP8
	LD	A,(DE)
	LD	(HL),A
	INC	HL
	LD	A,(DE)
	LD	(HL),A
	INC	HL
	LD	A,(DE)
	LD	(HL),A
	INC	HL
	LD	A,(DE)
	LD	(HL),A
	INC	HL
	LD	A,(DE)
	LD	(HL),A
	INC	HL
	LD	A,(DE)
	LD	(HL),A
	INC	HL
	LD	A,(DE)
	LD	(HL),A
	INC	HL
	LD	A,(DE)
	LD	(HL),A
	INC	HL
	DJNZ	.LP8
.TAILN
	LD	B,0			; self-modified: tail length
	LD	A,B
	OR	A
	JR	Z,.TDONE
.TLP
	LD	A,(DE)
	LD	(HL),A
	INC	HL
	DJNZ	.TLP
.TDONE
	ENDIF
	LD	BC,RTL_RDC_LOOPS
.WRDC
	LD	A,(IX+RTL_ISR_OFF)
	AND	ISR_RDC
	JR	NZ,.OK
	DEC	BC
	LD	A,B
	OR	C
	JR	NZ,.WRDC
	SCF
	RET
.OK
	LD	(IX+RTL_ISR_OFF),ISR_RDC
	LD	(IX+RTL_CR_OFF),CR_DMA_ABORT	; leave a clean, non-DMA state
	OR	A
	RET


; ------------------------------------------------------
; READ_PROM: 32 bytes from PROM (RSAR=0x0000, RBCR=32) into (HL).
; ------------------------------------------------------
; Excluded from UNETRTL.DLL (image budget): no PROM read there.
	IFNDEF	UNET_DLL
READ_PROM
	LD	BC,32
	LD	DE,0x0000
	JP	DMA_READ
	ENDIF



; ------------------------------------------------------
; DMA_WRITE: remote DMA write of BC bytes from (HL) to
; packet-RAM address DE.
; Out: CF=0 OK, CF=1 RDC timeout.
;
; Excluded from UNETRTL.DLL (image budget): the DLL's SEND_FRAME/
; SEND_FRAME_SG (IFDEF UNET_DLL above) call DMA_WRITE_SG instead;
; the only caller of this routine is the non-DLL SEND_FRAME body
; below, and nicram.asm.
; ------------------------------------------------------
	IFNDEF UNET_DLL
DMA_WRITE
	LD	IX,(RTL_BASE_PTR)
	LD	(IX+RTL_CR_OFF),CR_PAGE0_START
	LD	(IX+RTL_ISR_OFF),ISR_RDC
	LD	(IX+RTL_RBCR0_OFF),C
	LD	(IX+RTL_RBCR1_OFF),B
	LD	(IX+RTL_RSAR0_OFF),E
	LD	(IX+RTL_RSAR1_OFF),D
	LD	(IX+RTL_CR_OFF),CR_DMA_WRITE
	IF RTL_DMA_SETTLE > 0
	; Paced fallback loop (see DMA_READ).
	CALL	DMA_SETTLE		; let the chip arm the remote-write FIFO
.LOOP
	LD	A,(HL)
	LD	(IX+RTL_DATA_OFF),A
	CALL	DMA_SETTLE		; let the FIFO drain to packet RAM
	INC	HL
	DEC	BC
	LD	A,B
	OR	C
	JR	NZ,.LOOP
	ELSE
	; Fast path -- mirror of DMA_READ: fixed-address data port via
	; DE, 8 bytes per DJNZ pass + 0..7-byte tail.  Same <= 2047-byte
	; group-count limit; all callers stay <= 1536.
	LD	A,C
	AND	7
	LD	(.TAILN + 1),A		; self-mod: tail length 0..7
	SRL	B
	RR	C
	SRL	B
	RR	C
	SRL	B
	RR	C			; C = 8-byte group count
	PUSH	HL
	LD	HL,(RTL_BASE_PTR)
	LD	DE,RTL_DATA_OFF
	ADD	HL,DE
	EX	DE,HL			; DE = data port address
	POP	HL
	LD	A,C
	OR	A
	JR	Z,.TAILN
	LD	B,C
.LP8
	LD	A,(HL)
	LD	(DE),A
	INC	HL
	LD	A,(HL)
	LD	(DE),A
	INC	HL
	LD	A,(HL)
	LD	(DE),A
	INC	HL
	LD	A,(HL)
	LD	(DE),A
	INC	HL
	LD	A,(HL)
	LD	(DE),A
	INC	HL
	LD	A,(HL)
	LD	(DE),A
	INC	HL
	LD	A,(HL)
	LD	(DE),A
	INC	HL
	LD	A,(HL)
	LD	(DE),A
	INC	HL
	DJNZ	.LP8
.TAILN
	LD	B,0			; self-modified: tail length
	LD	A,B
	OR	A
	JR	Z,.TDONE
.TLP
	LD	A,(HL)
	LD	(DE),A
	INC	HL
	DJNZ	.TLP
.TDONE
	ENDIF
	LD	BC,RTL_RDC_LOOPS
.WRDC
	LD	A,(IX+RTL_ISR_OFF)
	AND	ISR_RDC
	JR	NZ,.OK
	DEC	BC
	LD	A,B
	OR	C
	JR	NZ,.WRDC
	SCF
	RET
.OK
	LD	(IX+RTL_ISR_OFF),ISR_RDC
	LD	(IX+RTL_CR_OFF),CR_DMA_ABORT	; leave a clean, non-DMA state
	OR	A
	RET

	IFDEF	USE_RTL_TX_CSUM
	IF RTL_DMA_SETTLE > 0
	ASSERT 0, "USE_RTL_TX_CSUM needs the fast remote-DMA path"
	ENDIF
; ------------------------------------------------------
; DMA_WRITE_CSUM: DMA_WRITE that also sums the bytes it writes as
; big-endian 16-bit words (a trailing odd byte as a high byte), the
; ones'-complement way of the IP/TCP checksum, in the same pass.  The
; sum is one carry chain through the whole loop: LD, INC HL, EXX, EX
; AF,AF' and DJNZ leave CF alone.  High bytes add into C, low bytes into
; C' (the alternate set is free: interrupts are off while the ISA window
; is open, and DSS keeps nothing there).  ~32 T/byte, against 20 for
; DMA_WRITE plus ~27 for a separate CSUM pass over the same bytes.
;   In:  HL = source, DE = packet-RAM address, BC = count (1..2047).
;   Out: CF=0 + HL = folded sum (not complemented); CF=1 RDC timeout.
;   Trashes A, BC, DE, BC', IX.
; ------------------------------------------------------
DMA_WRITE_CSUM
	LD	IX,(RTL_BASE_PTR)
	LD	(IX+RTL_CR_OFF),CR_PAGE0_START
	LD	(IX+RTL_ISR_OFF),ISR_RDC
	LD	(IX+RTL_RBCR0_OFF),C
	LD	(IX+RTL_RBCR1_OFF),B
	LD	(IX+RTL_RSAR0_OFF),E
	LD	(IX+RTL_RSAR1_OFF),D
	LD	(IX+RTL_CR_OFF),CR_DMA_WRITE
	LD	A,C
	AND	1
	LD	(.ODD + 1),A		; self-mod: trailing odd byte?
	SRL	B
	RR	C			; BC = word count
	LD	A,C
	AND	3
	LD	(.WTAIL + 1),A		; self-mod: words after the groups
	SRL	B
	RR	C
	SRL	B
	RR	C			; C = 4-word groups (<= 255)
	PUSH	HL
	LD	HL,(RTL_BASE_PTR)
	LD	DE,RTL_DATA_OFF
	ADD	HL,DE
	EX	DE,HL			; DE = data port address
	POP	HL
	LD	B,C
	EXX
	LD	C,0			; C' = low-byte sum
	EXX
	LD	C,0			; C = high-byte sum
	LD	A,B
	OR	A			; CF=0 starts the chain
	JR	Z,.WORDS
.LP8
	DUP	4
	LD	A,(HL)
	LD	(DE),A
	INC	HL
	ADC	A,C
	LD	C,A
	LD	A,(HL)
	LD	(DE),A
	INC	HL
	EXX
	ADC	A,C
	LD	C,A
	EXX
	EDUP
	DJNZ	.LP8
.WORDS
	EX	AF,AF'			; park the chain while testing the count
.WTAIL
	LD	A,0			; self-modified: 0..3 words
	OR	A
	JR	Z,.ODD
	LD	B,A
	EX	AF,AF'
.WLP
	LD	A,(HL)
	LD	(DE),A
	INC	HL
	ADC	A,C
	LD	C,A
	LD	A,(HL)
	LD	(DE),A
	INC	HL
	EXX
	ADC	A,C
	LD	C,A
	EXX
	DJNZ	.WLP
	EX	AF,AF'
.ODD
	LD	A,0			; self-modified: 1 = trailing odd byte
	OR	A
	JR	Z,.FOLD
	LD	B,(HL)
	LD	A,B
	LD	(DE),A
	EX	AF,AF'
	LD	A,C
	ADC	A,B			; high byte, low byte of the word is 0
	LD	C,A
	EXX
	LD	A,C
	ADC	A,0
	LD	C,A
	EXX
	EX	AF,AF'
.FOLD
	; The parked carry is out of a low-byte add: it belongs to the high
	; byte, and a carry out of that one wraps around to the low end.
	EXX
	LD	A,C
	EXX
	LD	L,A
	EX	AF,AF'
	LD	A,C
	ADC	A,0
	LD	H,A
	JR	NC,.SUMMED
	INC	HL			; H is 0 here: no further carry
.SUMMED
	JP	DMA_WRITE.TDONE		; RDC wait; keeps HL
	ENDIF
	ENDIF

	IFDEF	UNET_DLL
; ------------------------------------------------------
; DMA_WRITE_SG: zero-copy counterpart to DMA_WRITE for SEND_FRAME_SG.
; Streams THREE regions -- TX_BUF headers, the caller's own payload
; buffer, and virtual zero padding -- into ONE remote-DMA write burst,
; so the DP8390 sees a single TBCR-length frame without the payload
; ever being copied into TX_BUF.  Mirrors only DMA_WRITE's fast path;
; RTL_DMA_SETTLE's paced fallback has been dead code (EQU 0) on every
; card this driver has been tested against, and re-deriving it for a
; three-region burst is not worth the code size until a card needs it.
;   In: DE = packet-RAM destination address.
;       TX_SOURCE_PTR/TX_HDR_LEN = header region (HL/BC set by the
;       caller before entry, same as DMA_WRITE's HL/BC would be).
;       TX_PAY_PTR/TX_PAY_LEN = payload region (TX_PAY_LEN may be 0).
;       TX_LENGTH = total burst length (hdr + payload + pad).
;   Out: CF=0 OK, CF=1 RDC timeout.
; ------------------------------------------------------
DMA_WRITE_SG
	ASSERT	RTL_DMA_SETTLE = 0
	; Two bursts.  Payload + virtual pad first, at their place right
	; behind the header, summed on the way; then the header, which by
	; then carries the finished checksum (SEND_FRAME_SG_CSUM).  A retry
	; repeats both: .CSUM_PART is kept, so the field comes out the same.
	PUSH	DE			; header destination
	LD	HL,(TX_HDR_LEN)
	ADD	HL,DE
	EX	DE,HL			; DE = payload destination
	LD	HL,(TX_LENGTH)
	LD	BC,(TX_HDR_LEN)
	OR	A
	SBC	HL,BC
	LD	B,H
	LD	C,L			; BC = payload + pad
	LD	A,B
	OR	C
	JR	Z,.SUMMED		; HL = 0: nothing to sum
	CALL	.START
	LD	HL,(TX_PAY_PTR)
	LD	BC,(TX_PAY_LEN)
	CALL	.PUSH_SUM		; HL = payload sum
	PUSH	HL
	; Virtual pad: TX_LENGTH - TX_HDR_LEN - TX_PAY_LEN zero bytes,
	; written straight to the data port -- never into any buffer.
	LD	HL,(TX_LENGTH)
	LD	BC,(TX_HDR_LEN)
	OR	A
	SBC	HL,BC
	LD	BC,(TX_PAY_LEN)
	SBC	HL,BC
	LD	B,H
	LD	C,L
	CALL	.PUSH_ZERO
	CALL	.WAIT_RDC
	POP	HL
	JR	C,.FAIL
.SUMMED
	LD	DE,0
.CSUM_FIELD	EQU	$-2		; SEND_FRAME_SG_CSUM: field address, else 0
	LD	A,D
	OR	E
	JR	Z,.HEADER
	LD	BC,0
.CSUM_PART	EQU	$-2		; TX_CSUM_PART: sum of the rest
	ADD	HL,BC
	JR	NC,.FIELD
	INC	HL			; <= 0xFFFE before: no new carry
.FIELD
	LD	A,H
	CPL
	LD	(DE),A
	INC	DE
	LD	A,L
	CPL
	LD	(DE),A
.HEADER
	POP	DE
	LD	BC,(TX_HDR_LEN)
	CALL	.START
	LD	HL,(TX_SOURCE_PTR)
	LD	BC,(TX_HDR_LEN)
	CALL	.PUSH_SUM		; the sum of the header is not needed
.WAIT_RDC
	LD	IX,(RTL_BASE_PTR)
	LD	BC,RTL_RDC_LOOPS
.WRDC
	LD	A,(IX+RTL_ISR_OFF)
	AND	ISR_RDC
	JR	NZ,.OK
	DEC	BC
	LD	A,B
	OR	C
	JR	NZ,.WRDC
	SCF
	RET
.FAIL
	POP	DE
	RET
.OK
	LD	(IX+RTL_ISR_OFF),ISR_RDC
	LD	(IX+RTL_CR_OFF),CR_DMA_ABORT
	OR	A
	RET
.START
	; Arm a remote-DMA write of BC bytes to packet RAM at DE.
	; Out: DE = fixed data-port address.  Trashes HL, IX.
	LD	IX,(RTL_BASE_PTR)
	LD	(IX+RTL_CR_OFF),CR_PAGE0_START
	LD	(IX+RTL_ISR_OFF),ISR_RDC
	LD	(IX+RTL_RBCR0_OFF),C
	LD	(IX+RTL_RBCR1_OFF),B
	LD	(IX+RTL_RSAR0_OFF),E
	LD	(IX+RTL_RSAR1_OFF),D
	LD	(IX+RTL_CR_OFF),CR_DMA_WRITE
	LD	HL,(RTL_BASE_PTR)
	LD	DE,RTL_DATA_OFF
	ADD	HL,DE
	EX	DE,HL
	RET
.PUSH_SUM
	; Copy BC (0..2047) bytes from (HL) to the fixed data port at (DE)
	; and sum them as big-endian 16-bit words (a trailing odd byte as a
	; high byte), the ones'-complement way of the IP/TCP checksum.
	; High bytes add into C, low bytes into IXL, one carry chain: the
	; carry of a high-byte add is the end-around one of the low byte.
	; No alternate registers -- the UNET ABI does not hand them over.
	; ~33 T/byte.  Out: HL = sum (not complemented).  Preserves DE.
	; Trashes A, BC, IXL.
	LD	A,C
	LD	(.SUM_TAIL),A		; bit 0: odd byte; bits 1-2: words
	SRL	B
	RR	C
	SRL	B
	RR	C
	SRL	B
	RR	C			; C = 8-byte groups (B = 0)
	LD	B,C
	LD	C,0
	LD	IXL,C
	LD	A,B
	OR	A			; CF = 0 starts the chain
	JR	Z,.SUM_WORDS
.SUM_LP
	DUP	4
	LD	A,(HL)
	LD	(DE),A
	INC	HL
	ADC	A,C
	LD	C,A
	LD	A,(HL)
	LD	(DE),A
	INC	HL
	ADC	A,IXL
	LD	IXL,A
	EDUP
	DJNZ	.SUM_LP
	CALL	.SUM_FOLD
.SUM_WORDS
	LD	A,0
.SUM_TAIL	EQU	$-1
	AND	6
	JR	Z,.SUM_ODD
	RRCA				; CF = 0
	LD	B,A
.SUM_WLP
	LD	A,(HL)
	LD	(DE),A
	INC	HL
	ADC	A,C
	LD	C,A
	LD	A,(HL)
	LD	(DE),A
	INC	HL
	ADC	A,IXL
	LD	IXL,A
	DJNZ	.SUM_WLP
	CALL	.SUM_FOLD
.SUM_ODD
	LD	A,(.SUM_TAIL)
	RRA
	JR	NC,.SUM_DONE
	LD	A,(HL)
	LD	(DE),A
	ADD	A,C
	LD	C,A
	LD	A,IXL
	ADC	A,0
	LD	IXL,A
	CALL	.SUM_FOLD
.SUM_DONE
	LD	H,C
	LD	A,IXL
	LD	L,A
	RET
.SUM_FOLD
	; CF = carry out of a low-byte add: it belongs to the high byte,
	; and a carry out of that one wraps around to the low byte.
	LD	A,C
	ADC	A,0
	LD	C,A
	LD	A,IXL
	ADC	A,0
	LD	IXL,A
	RET	NC
	INC	C			; C was 0 after its wrap: no new carry
	RET
.PUSH_ZERO
	; Write BC zero bytes to the fixed data port at (DE), without
	; reading any buffer.  Preserves DE.  Trashes A, BC.
	LD	A,B
	OR	C
	RET	Z
	XOR	A
.ZLP
	LD	(DE),A
	DEC	BC
	LD	A,B
	OR	C
	JR	NZ,.ZLP
	RET
	ENDIF


; ------------------------------------------------------
; DMA_SETTLE: short busy-wait giving the chip's remote-DMA FIFO
; time to present (read) or accept (write) a byte.  No DSS calls,
; no chip access -- safe with the ISA window open.  Preserves all
; registers the DMA loops rely on (A, BC, DE, HL, IX).
; ------------------------------------------------------
DMA_SETTLE
	IF RTL_DMA_SETTLE > 0
	PUSH	AF
	PUSH	BC
	LD	B,RTL_DMA_SETTLE
.SD
	DJNZ	.SD
	POP	BC
	POP	AF
	ENDIF
	RET


; ======================================================
; High-level helpers, each gated by USE_RTL_<name>.
; ======================================================

PTX_LOOPS	EQU 16000
TX_IDLE_LOOPS	EQU 16000
TX_CLEAR_TRIES	EQU 32
TX_DMA_TRIES	EQU 3
TX_VERIFY_PREFIX EQU 42			; ETH + IPv4/ARP header prefix
TX_STATUS_BITS	EQU ISR_PTX | ISR_TXE
; RX->TX settle guard, ms.  A v0.2.6 A/B test on the ORIGINAL (since
; replaced) card showed TX right after RX could corrupt the frame;
; 20 ms (one 50 Hz tick) papered over it at a devastating cost: every
; TCP ACK during a download and every data segment during an upload
; paid it, capping transfers at ~30 KB/s.  The replacement card shows
; no such anomaly, and SEND_FRAME's prefix read-back + retries catch
; a corrupted load anyway.  Raise above 0 only if TX_ERR_VERIFY
; failures reappear on hardware; 0 compiles the guard out entirely.
RX_TO_TX_GUARD_MS EQU 0

; TX_LAST_STAGE values.  Success walks 01 -> 04; E* values
; identify the exact failed transition for capture-then-print
; diagnostics after the caller closes the ISA window.
TX_STAGE_IDLE	EQU 0x01
TX_STAGE_DMA	EQU 0x02
TX_STAGE_ARMED	EQU 0x03
TX_STAGE_DONE	EQU 0x04
TX_ERR_DMA	EQU 0xE0
TX_ERR_BUSY	EQU 0xE1
TX_ERR_STALE_ISR EQU 0xE2
TX_ERR_CMD	EQU 0xE3			; reserved: old TXP re-trigger probe
TX_ERR_TIMEOUT	EQU 0xE4
TX_ERR_TXE	EQU 0xE5
TX_ERR_VERIFY	EQU 0xE6

TX_LAST_STAGE	EQU RTL_TX_LAST_STAGE
TX_LAST_ISR	EQU RTL_TX_LAST_ISR
TX_LAST_TSR	EQU RTL_TX_LAST_TSR
TX_LAST_CR	EQU RTL_TX_LAST_CR
TX_SOURCE_PTR	EQU RTL_TX_SOURCE_PTR
TX_LENGTH	EQU RTL_TX_LENGTH
TX_RETRY_LEFT	EQU RTL_TX_RETRY_LEFT
TX_VERIFY_BUF	EQU RTL_TX_VERIFY_BUF
TX_LAST_CLDA	EQU RTL_TX_LAST_CLDA
TX_CFG0_PRE	EQU RTL_TX_CFG0_PRE
TX_CFG3_PRE	EQU RTL_TX_CFG3_PRE
TX_CFG0_POST	EQU RTL_TX_CFG0_POST
TX_CFG3_POST	EQU RTL_TX_CFG3_POST
TX_LAST_NCR	EQU RTL_TX_LAST_NCR
TX_LAST_TPSR	EQU RTL_TX_LAST_TPSR
	IFDEF	UNET_DLL
TX_HDR_LEN	EQU RTL_TX_HDR_LEN
TX_PAY_PTR	EQU RTL_TX_PAY_PTR
TX_PAY_LEN	EQU RTL_TX_PAY_LEN
TX_CSUM_PART	EQU DMA_WRITE_SG.CSUM_PART
	ELSE
	IFDEF	USE_RTL_SEND_FRAME_SG
TX_PAY_PTR	EQU RTL_TX_PAY_PTR
TX_PAY_LEN	EQU RTL_TX_PAY_LEN
	ENDIF
	ENDIF

; ------------------------------------------------------
; INIT_NORMAL: full chip init for normal TX/RX.
;   In:  HL = pointer to 6-byte MAC for PAR0..5.
;        A  = RCR value (RCR_AB / 0).
; Trashes A, BC, DE, HL.
; ------------------------------------------------------
	IFDEF USE_RTL_INIT_NORMAL
INIT_NORMAL
	LD	(.RCR_VALUE),A
	LD	(RTL_RCR_SHADOW),A	; RECOVER_OVERFLOW restores this value
	XOR	A
	LD	(RTL_RX_TO_TX_PENDING),A
	PUSH	HL
	LD	IX,(RTL_BASE_PTR)
	LD	A,CR_PAGE0_STOP
	CALL	SELECT_PAGE
	LD	(IX+RTL_DCR_OFF),DCR_INIT
	LD	(IX+RTL_RBCR0_OFF),0
	LD	(IX+RTL_RBCR1_OFF),0
	; Keep RX out of the ring while PAR/CURR/MAR are still being
	; programmed.  Enabling normal receive too early is harmless in
	; MAME but unstable on real DP8390/RTL8019AS hardware.
	LD	(IX+RTL_RCR_OFF),RCR_MON
	LD	(IX+RTL_TCR_OFF),TCR_LB_INTERNAL
	LD	A,(RTL_TPSR_PAGE)
	LD	(IX+RTL_TPSR_OFF),A
	LD	A,(RTL_PSTART_PAGE)
	LD	(IX+RTL_PSTART_OFF),A
	LD	A,(RTL_PSTOP_PAGE)
	LD	(IX+RTL_PSTOP_OFF),A
	LD	A,(RTL_PSTART_PAGE)
	LD	(IX+RTL_BNRY_OFF),A
	LD	(RTL_BNRY_SHADOW),A
	LD	(IX+RTL_ISR_OFF),0xFF
	LD	(IX+RTL_IMR_OFF),0
	; Page 1: PAR + CURR + MAR.  A lost page switch here would write
	; the MAC over PSTART/PSTOP/BNRY/TPSR, so it is read back.
	LD	A,CR_PAGE1_STOP
	CALL	SELECT_PAGE
	POP	HL
	; LDIR target (DE) = IX + PAR0_OFF.
	PUSH	IX
	POP	DE
	LD	A,RTL_PAR0_OFF
	ADD	A,E
	LD	E,A
	LD	A,0
	ADC	A,D
	LD	D,A
	LD	BC,6
	LDIR
	LD	A,(RTL_PSTART_PAGE)
	INC	A
	LD	(IX+RTL_CURR_OFF),A
	INC	DE			; LDIR left DE immediately after CURR
	LD	B,8
	XOR	A
.CLR_MAR
	LD	(DE),A
	INC	DE
	DJNZ	.CLR_MAR
	LD	A,CR_PAGE0_START
	CALL	SELECT_PAGE
	LD	(IX+RTL_TCR_OFF),TCR_NORMAL
	LD	A,(.RCR_VALUE)
	LD	(IX+RTL_RCR_OFF),A
	RET
.RCR_VALUE	DB 0
	ENDIF


; ------------------------------------------------------
; INIT_LOOPBACK: init for internal MAC loopback test.
;   DCR=0x40, TCR=0x02, RCR=RCR_AB.
; In: HL = MAC ptr.
; ------------------------------------------------------
	IFDEF USE_RTL_INIT_LOOPBACK
INIT_LOOPBACK
	XOR	A
	LD	(RTL_RX_TO_TX_PENDING),A
	PUSH	HL
	LD	IX,(RTL_BASE_PTR)
	LD	A,CR_PAGE0_STOP
	CALL	SELECT_PAGE
	LD	(IX+RTL_DCR_OFF),DCR_LOOPBACK
	LD	(IX+RTL_RBCR0_OFF),0
	LD	(IX+RTL_RBCR1_OFF),0
	LD	(IX+RTL_RCR_OFF),RCR_AB
	LD	(IX+RTL_TCR_OFF),TCR_LB_INTERNAL
	LD	A,(RTL_TPSR_PAGE)
	LD	(IX+RTL_TPSR_OFF),A
	LD	A,(RTL_PSTART_PAGE)
	LD	(IX+RTL_PSTART_OFF),A
	LD	A,(RTL_PSTOP_PAGE)
	LD	(IX+RTL_PSTOP_OFF),A
	LD	A,(RTL_PSTART_PAGE)
	LD	(IX+RTL_BNRY_OFF),A
	LD	(RTL_BNRY_SHADOW),A
	LD	(IX+RTL_ISR_OFF),0xFF
	LD	(IX+RTL_IMR_OFF),0
	LD	A,CR_PAGE1_STOP
	CALL	SELECT_PAGE
	POP	HL
	PUSH	IX
	POP	DE
	LD	A,RTL_PAR0_OFF
	ADD	A,E
	LD	E,A
	LD	A,0
	ADC	A,D
	LD	D,A
	LD	BC,6
	LDIR
	LD	A,(RTL_PSTART_PAGE)
	INC	A
	LD	(IX+RTL_CURR_OFF),A
	INC	DE
	LD	B,8
	XOR	A
.CLR_MAR
	LD	(DE),A
	INC	DE
	DJNZ	.CLR_MAR
	LD	A,CR_PAGE0_START
	CALL	SELECT_PAGE
	RET
	ENDIF


; ------------------------------------------------------
; WAIT_PTX: wait for a NEW transmit result.  SEND_FRAME has
; already verified that stale PTX/TXE bits were clear before
; issuing TXP, so either bit here belongs to this transmission.
; PTX succeeds; TXE is an immediate failure (do not burn the
; whole timeout waiting for PTX after the chip reported an error).
; ------------------------------------------------------
	IFDEF USE_RTL_WAIT_PTX
; TX_COUNT_FAIL: saturating count of SEND_FRAME/WAIT_PTX failures.
; The app failure dumps print it next to ovw -- it separates a
; deaf receiver (tx=0) from a dead transmitter (tx>0: our ACKs
; never leave, the peer retransmits into silence).  Preserves
; flags contract of the failure exits: callers SCF after it.
TX_COUNT_FAIL
	LD	A,(RTL_TX_FAIL_COUNT)
	INC	A
	RET	Z			; saturate at 255
	LD	(RTL_TX_FAIL_COUNT),A
	RET

WAIT_PTX
	LD	IX,(RTL_BASE_PTR)
	LD	BC,PTX_LOOPS
.LP
	LD	A,(IX+RTL_ISR_OFF)
	AND	TX_STATUS_BITS
	JR	NZ,.EVENT
	DEC	BC
	LD	A,B
	OR	C
	JR	NZ,.LP
	LD	A,TX_ERR_TIMEOUT
	LD	(TX_LAST_STAGE),A
	CALL	CAPTURE_TX_STATE
	CALL	TX_COUNT_FAIL
	SCF
	RET
.EVENT
	CALL	CAPTURE_TX_STATE
	IFNDEF	UNET_DLL
	CALL	CAPTURE_TX_PHY_POST
	ENDIF
	LD	A,(TX_LAST_ISR)
	AND	ISR_TXE
	JR	NZ,.TX_ERROR
	LD	A,TX_STATUS_BITS
	LD	(IX+RTL_ISR_OFF),A
	LD	A,TX_STAGE_DONE
	LD	(TX_LAST_STAGE),A
	OR	A
	RET
.TX_ERROR
	LD	A,TX_STATUS_BITS
	LD	(IX+RTL_ISR_OFF),A
	LD	A,TX_ERR_TXE
	LD	(TX_LAST_STAGE),A
	CALL	TX_COUNT_FAIL
	SCF
	RET
	ENDIF


; ------------------------------------------------------
; SEND_FRAME: DMA-write BC bytes from (HL) to the packet RAM
; page selected by RTL_TPSR_INIT, set TBCR, trigger TX, wait PTX.
;   In: HL = source, BC = length.
; ------------------------------------------------------
	IFDEF USE_RTL_SEND_FRAME
	IFDEF	UNET_DLL
; ------------------------------------------------------
; SEND_FRAME / SEND_FRAME_SG: zero-copy scatter-gather transmit
; (UNET_DLL build only).  SEND_FRAME_SG streams a small header
; region (built by the caller in TX_BUF) plus the caller's OWN
; payload buffer into ONE remote-DMA burst via DMA_WRITE_SG, so the
; payload is never copied into TX_BUF -- this is what lets TX_BUF
; shrink to RESOLVE_MAX_FRAME (320 bytes) while UDP/TCP payloads
; stream straight from the application buffer.  Plain SEND_FRAME is
; a thin wrapper that zeroes the payload descriptor and falls into
; the same tail, so every existing single-buffer caller (ARP reply,
; SYN/ACK/FIN, ICMP echo, DNS query) needs no changes.
;   SEND_FRAME:    In: HL = source, BC = length (unchanged ABI).
;   SEND_FRAME_SG: In: HL = header buffer (TX_BUF), BC = header
;                  length; TX_PAY_PTR/TX_PAY_LEN = payload
;                  descriptor, set by the caller first (TX_PAY_LEN=0
;                  behaves exactly like plain SEND_FRAME).
;   Out (both): CF=0 sent; CF=1 failed (TX_LAST_STAGE/TX_LAST_ISR/...).
;   Trashes A, BC, DE, HL, IX.
; ------------------------------------------------------
SEND_FRAME
	XOR	A
	LD	(TX_PAY_LEN),A
	LD	(TX_PAY_LEN+1),A
SEND_FRAME_SG
	LD	DE,0
; SEND_FRAME_SG_CSUM: SEND_FRAME_SG that also completes a checksum: DE =
; address of its big-endian field inside the header buffer, TX_CSUM_PART
; = the sum of everything else it covers (field taken as 0, not
; complemented).  The payload is summed on its way to the card; it must
; start at an even offset of the checksummed span.
SEND_FRAME_SG_CSUM
	LD	(DMA_WRITE_SG.CSUM_FIELD),DE
	LD	(TX_SOURCE_PTR),HL
	LD	(TX_HDR_LEN),BC
	; Ethernet minimum (60 bytes without FCS) applies to header+
	; payload together.  Padding is virtual -- synthesized on the
	; wire by DMA_WRITE_SG -- so, unlike the non-DLL body below,
	; nothing is ever written into the header or payload buffer to
	; reach it.
	LD	HL,(TX_PAY_LEN)
	ADD	HL,BC
	LD	B,H
	LD	C,L
	LD	A,B
	OR	A
	JR	NZ,.LEN_OK
	LD	A,C
	CP	60
	JR	NC,.LEN_OK
	LD	BC,60
.LEN_OK
	LD	(TX_LENGTH),BC
	; Mark the collision count invalid until CAPTURE_TX_STATE reads it.
	; The PHY/TPSR captures of the EXE build do not exist here.
	LD	A,0xFF
	LD	(TX_LAST_NCR),A
	; A successful RX immediately followed by TX was unreliable on the
	; ORIGINAL card (see RX_TO_TX_GUARD_MS above); the guard compiles
	; out at 0 and can be re-enabled there if TX verify errors return.
	IF RX_TO_TX_GUARD_MS > 0
	LD	A,(RTL_RX_TO_TX_PENDING)
	OR	A
	JR	Z,.NO_RX_GUARD
	XOR	A
	LD	(RTL_RX_TO_TX_PENDING),A
	CALL	@ISA.ISA_CLOSE
	LD	HL,RX_TO_TX_GUARD_MS
	CALL	UTIL.DELAY_MS
	CALL	@ISA.ISA_OPEN
.NO_RX_GUARD
	ENDIF
	LD	IX,(RTL_BASE_PTR)
	; Never overwrite TPSR packet RAM while an earlier transmit is
	; still active.  More importantly, this establishes a clean
	; transition instead of treating the previous packet's PTX as
	; completion of the new one.
	LD	BC,TX_IDLE_LOOPS
.WAIT_IDLE
	LD	A,(IX+RTL_CR_OFF)
	AND	CR_TXP
	JR	Z,.IDLE
	DEC	BC
	LD	A,B
	OR	C
	JR	NZ,.WAIT_IDLE
	LD	A,TX_ERR_BUSY
	LD	(TX_LAST_STAGE),A
	CALL	CAPTURE_TX_STATE
	CALL	TX_COUNT_FAIL
	SCF
	RET
.IDLE
	LD	A,TX_STAGE_IDLE
	LD	(TX_LAST_STAGE),A
	LD	A,TX_DMA_TRIES
	LD	(TX_RETRY_LEFT),A
.DMA_ATTEMPT
	LD	A,(RTL_TPSR_PAGE)
	LD	D,A
	LD	E,0
	CALL	DMA_WRITE_SG
	JR	C,.DMA_ERROR
	; A successful RDC only proves that the byte count reached zero.
	; Read back the protocol/header prefix before TXP so a marginal ISA
	; write cannot silently turn into PTX=success for a malformed frame.
	; The short (max 42-byte) verification keeps the ISA-open interval
	; bounded; it covers both MAC addresses, EtherType and the complete
	; IPv4 header (or most of an ARP body).  Header regions are always
	; >= 42 bytes for every SG caller (UDP 42, TCP data 54), so this
	; reads only the header buffer, never the payload.
	LD	HL,(TX_SOURCE_PTR)
	LD	BC,(TX_HDR_LEN)
	CALL	VERIFY_TX_PREFIX
	JR	NC,.DMA_OK
	LD	A,TX_ERR_VERIFY
	JR	.DMA_RETRY
.DMA_ERROR
	LD	A,TX_ERR_DMA
.DMA_RETRY
	LD	(TX_LAST_STAGE),A
	LD	HL,TX_RETRY_LEFT
	DEC	(HL)
	JR	NZ,.DMA_ATTEMPT
	CALL	CAPTURE_TX_STATE
	CALL	TX_COUNT_FAIL
	SCF
	RET
.DMA_OK
	; Stage 02 now means DMA write AND prefix read-back both passed.
	LD	A,TX_STAGE_DMA
	LD	(TX_LAST_STAGE),A
	; DMA_WRITE_SG loaded IX; reuse it for status/TBCR/CR.
	LD	IX,(RTL_BASE_PTR)
	LD	BC,(TX_LENGTH)
	LD	(IX+RTL_TBCR0_OFF),C
	LD	(IX+RTL_TBCR1_OFF),B
	; TPSR is re-asserted per frame (Crynwr's send_pkt does the same):
	; a single lost TPSR write at init would otherwise transmit the
	; wrong packet-RAM page, with PTX reporting success, until the
	; next INIT.
	LD	A,(RTL_TPSR_PAGE)
	LD	(IX+RTL_TPSR_OFF),A
	; ISR is write-one-to-clear.  Clear BOTH terminal TX bits and
	; read them back until clear.  The old code wrote PTX once and
	; immediately polled it after TXP; a delayed or lost clear can let
	; the previous ARP's PTX masquerade as completion of the following
	; ICMP frame.  The field retest will show whether this was the
	; observed failure or only a latent repeat-TX bug.
	LD	B,TX_CLEAR_TRIES
.CLEAR_STATUS
	LD	A,TX_STATUS_BITS
	LD	(IX+RTL_ISR_OFF),A
	LD	A,(IX+RTL_ISR_OFF)
	AND	TX_STATUS_BITS
	JR	Z,.STATUS_CLEAR
	DJNZ	.CLEAR_STATUS
	LD	A,TX_ERR_STALE_ISR
	LD	(TX_LAST_STAGE),A
	CALL	CAPTURE_TX_STATE
	CALL	TX_COUNT_FAIL
	SCF
	RET
.STATUS_CLEAR
	; TXP is an edge-like command and MUST be written exactly once.
	; Do not re-issue it when an immediate CR/ISR read has not yet
	; exposed TXP/PTX: on real hardware those reads can lag, and the
	; old three-try "acceptance" probe produced three ARP frames and
	; could disturb an in-progress unicast transmission.  WAIT_PTX
	; proves acceptance by observing a new PTX/TXE; no event -> E4.
	LD	(IX+RTL_CR_OFF),CR_PAGE0_START | CR_TXP
	LD	A,TX_STAGE_ARMED
	LD	(TX_LAST_STAGE),A
	JP	WAIT_PTX
	ELSE
	IFDEF	USE_RTL_SEND_FRAME_SG
; ------------------------------------------------------
; SEND_FRAME_SG (EXE builds, USE_RTL_SEND_FRAME_SG): transmit a header
; region (HL = buffer, BC = length) followed by a payload region
; (TX_PAY_PTR/TX_PAY_LEN, set by the caller first) without copying the
; payload.  Two remote-DMA bursts fill consecutive packet RAM.  Unlike
; the DLL variant there is no virtual padding: the caller guarantees
; header + payload >= 60 bytes and header >= TX_VERIFY_PREFIX bytes, so
; the read-back verify covers only the header buffer.
;   Out: as SEND_FRAME.
; ------------------------------------------------------
	IFDEF	USE_RTL_TX_CSUM
TX_CSUM_FIELD	EQU	SEND_FRAME.CSUM_FIELD
; ------------------------------------------------------
; SEND_FRAME_SG_CSUM (USE_RTL_TX_CSUM): SEND_FRAME_SG that also finishes a
; 16-bit ones'-complement checksum over the payload while writing it
; (DMA_WRITE_CSUM), so the caller sums only its headers.
;   In:  as SEND_FRAME_SG (TX_PAY_LEN >= 1), plus DE = sum of everything
;        else the checksum covers (not complemented, checksum field taken
;        as 0) and TX_CSUM_FIELD = address of the big-endian checksum
;        field inside the header buffer.  The payload must start at an
;        even offset of the checksummed span.
;   Out: as SEND_FRAME; the field holds the complemented sum.
; ------------------------------------------------------
SEND_FRAME_SG_CSUM
	LD	(SEND_FRAME.CSUM_PART),DE
	LD	A,1
	JR	SEND_FRAME_SG.MODE
	ENDIF
SEND_FRAME_SG
	IFDEF	USE_RTL_TX_CSUM
	XOR	A
.MODE
	LD	(SEND_FRAME.CSUM_ON),A
	ENDIF
	LD	(TX_SOURCE_PTR),HL
	LD	HL,(TX_PAY_LEN)
	ADD	HL,BC
	LD	B,H
	LD	C,L
	JR	SEND_FRAME.LEN_OK
	ENDIF
SEND_FRAME
	IFDEF	USE_RTL_SEND_FRAME_SG
	XOR	A
	LD	(TX_PAY_LEN),A		; plain frame: no payload region
	LD	(TX_PAY_LEN+1),A
	IFDEF	USE_RTL_TX_CSUM
	LD	(.CSUM_ON),A
	ENDIF
	ENDIF
	LD	(TX_SOURCE_PTR),HL
	; Enforce the Ethernet minimum payload (60 bytes without FCS).
	; The DP8390 transmits exactly TBCR bytes -- it never pads --
	; so a shorter frame (TCP SYN = 58, pure ACK = 54) leaves the
	; card as a runt that real switches drop silently.  MAME/pcap
	; masked this: frames injected through the host NIC get padded
	; by its hardware on transmit.  The source buffer must have
	; room for 60 bytes; every caller builds frames in a TX buffer
	; of at least that size.
	LD	A,B
	OR	A
	JR	NZ,.LEN_OK
	LD	A,C
	CP	60
	JR	NC,.LEN_OK
	PUSH	HL
	ADD	HL,BC			; B=0 here: HL -> first pad byte
	LD	A,60
	SUB	C
	LD	B,A			; pad count (1..60)
	XOR	A
.PAD_LP
	LD	(HL),A
	INC	HL
	DJNZ	.PAD_LP
	POP	HL
	LD	BC,60
.LEN_OK
	LD	(TX_LENGTH),BC
	; Mark per-attempt PHY diagnostics invalid until their exact phase is
	; reached.  This prevents a pre-TX failure from printing values left by
	; an older frame.
	LD	A,0xFF
	LD	(TX_CFG0_PRE),A
	LD	(TX_CFG3_PRE),A
	LD	(TX_CFG0_POST),A
	LD	(TX_CFG3_POST),A
	LD	(TX_LAST_NCR),A
	LD	(TX_LAST_TPSR),A
	; A successful RX immediately followed by TX was unreliable on the
	; ORIGINAL card (see RX_TO_TX_GUARD_MS above); the guard compiles
	; out at 0 and can be re-enabled there if TX verify errors return.
	IF RX_TO_TX_GUARD_MS > 0
	LD	A,(RTL_RX_TO_TX_PENDING)
	OR	A
	JR	Z,.NO_RX_GUARD
	XOR	A
	LD	(RTL_RX_TO_TX_PENDING),A
	CALL	@ISA.ISA_CLOSE
	LD	HL,RX_TO_TX_GUARD_MS
	CALL	UTIL.DELAY_MS
	CALL	@ISA.ISA_OPEN
.NO_RX_GUARD
	ENDIF
	LD	IX,(RTL_BASE_PTR)
	; Never overwrite TPSR packet RAM while an earlier transmit is
	; still active.  More importantly, this establishes a clean
	; transition instead of treating the previous packet's PTX as
	; completion of the new one.
	LD	BC,TX_IDLE_LOOPS
.WAIT_IDLE
	LD	A,(IX+RTL_CR_OFF)
	AND	CR_TXP
	JR	Z,.IDLE
	DEC	BC
	LD	A,B
	OR	C
	JR	NZ,.WAIT_IDLE
	LD	A,TX_ERR_BUSY
	LD	(TX_LAST_STAGE),A
	CALL	CAPTURE_TX_STATE
	CALL	TX_COUNT_FAIL
	SCF
	RET
.IDLE
	LD	A,TX_STAGE_IDLE
	LD	(TX_LAST_STAGE),A
	LD	A,TX_DMA_TRIES
	LD	(TX_RETRY_LEFT),A
.DMA_ATTEMPT
	LD	HL,(TX_SOURCE_PTR)
	LD	A,(RTL_TPSR_PAGE)
	LD	D,A
	LD	E,0
	LD	BC,(TX_LENGTH)
	IFDEF	USE_RTL_SEND_FRAME_SG
	IFDEF	USE_RTL_TX_CSUM
	LD	A,0
.CSUM_ON	EQU	$-1		; SEND_FRAME_SG_CSUM: 1
	OR	A
	JR	NZ,.CSUM_DMA
	ENDIF
	; Header burst = TX_LENGTH - TX_PAY_LEN; then the payload burst
	; continues at the next packet-RAM address.
	PUSH	HL
	LD	HL,(TX_PAY_LEN)
	LD	A,C
	SUB	L
	LD	C,A
	LD	A,B
	SBC	A,H
	LD	B,A
	POP	HL
	PUSH	BC
	CALL	DMA_WRITE
	POP	HL			; HL = header length (flags kept)
	JR	C,.DMA_ERROR
	LD	BC,(TX_PAY_LEN)
	LD	A,B
	OR	C
	JR	Z,.PAYLOAD_DONE
	LD	A,(RTL_TPSR_PAGE)
	ADD	A,H
	LD	D,A
	LD	E,L
	LD	HL,(TX_PAY_PTR)
	CALL	DMA_WRITE
	JR	C,.DMA_ERROR
	IFDEF	USE_RTL_TX_CSUM
	JR	.PAYLOAD_DONE
.CSUM_DMA
	; Payload first, summed while it is written; then the header with
	; the finished checksum.  .CSUM_PART is kept, so a retry writes the
	; same field again.
	LD	HL,(TX_LENGTH)
	LD	BC,(TX_PAY_LEN)
	OR	A
	SBC	HL,BC
	PUSH	HL			; header length
	LD	A,(RTL_TPSR_PAGE)
	ADD	A,H
	LD	D,A
	LD	E,L
	LD	HL,(TX_PAY_PTR)
	CALL	DMA_WRITE_CSUM		; HL = payload sum
	POP	BC
	JR	C,.DMA_ERROR
	LD	DE,0
.CSUM_PART	EQU	$-2
	ADD	HL,DE
	JR	NC,.CSUM_ADDED
	INC	HL
.CSUM_ADDED
	EX	DE,HL
	LD	HL,0
.CSUM_FIELD	EQU	$-2
	LD	A,D
	CPL
	LD	(HL),A
	INC	HL
	LD	A,E
	CPL
	LD	(HL),A
	LD	HL,(TX_SOURCE_PTR)
	LD	A,(RTL_TPSR_PAGE)
	LD	D,A
	LD	E,0
	CALL	DMA_WRITE
	JR	C,.DMA_ERROR
	ENDIF
.PAYLOAD_DONE
	ELSE
	CALL	DMA_WRITE
	JR	C,.DMA_ERROR
	ENDIF
	; A successful RDC only proves that the byte count reached zero.
	; Read back the protocol/header prefix before TXP so a marginal ISA
	; write cannot silently turn into PTX=success for a malformed frame.
	; The short (max 42-byte) verification keeps the ISA-open interval
	; bounded; it covers both MAC addresses, EtherType and the complete
	; IPv4 header (or most of an ARP body).
	LD	HL,(TX_SOURCE_PTR)
	LD	BC,(TX_LENGTH)
	CALL	VERIFY_TX_PREFIX
	JR	NC,.DMA_OK
	LD	A,TX_ERR_VERIFY
	JR	.DMA_RETRY
.DMA_ERROR
	LD	A,TX_ERR_DMA
.DMA_RETRY
	LD	(TX_LAST_STAGE),A
	LD	HL,TX_RETRY_LEFT
	DEC	(HL)
	IFDEF	USE_RTL_TX_CSUM
	JP	NZ,.DMA_ATTEMPT		; the checksum branch is in between
	ELSE
	JR	NZ,.DMA_ATTEMPT
	ENDIF
	CALL	CAPTURE_TX_STATE
	CALL	TX_COUNT_FAIL
	SCF
	RET
.DMA_OK
	; Stage 02 now means DMA write AND prefix read-back both passed.
	LD	A,TX_STAGE_DMA
	LD	(TX_LAST_STAGE),A
	; DMA_WRITE loaded IX; reuse it for status/TBCR/CR.
	LD	IX,(RTL_BASE_PTR)
	LD	BC,(TX_LENGTH)
	LD	(IX+RTL_TBCR0_OFF),C
	LD	(IX+RTL_TBCR1_OFF),B
	; TPSR is re-asserted per frame (Crynwr's send_pkt does the same):
	; a single lost TPSR write at init would otherwise transmit the
	; wrong packet-RAM page, with PTX reporting success, until the
	; next INIT.
	LD	A,(RTL_TPSR_PAGE)
	LD	(IX+RTL_TPSR_OFF),A
	; ISR is write-one-to-clear.  Clear BOTH terminal TX bits and
	; read them back until clear.  The old code wrote PTX once and
	; immediately polled it after TXP; a delayed or lost clear can let
	; the previous ARP's PTX masquerade as completion of the following
	; ICMP frame.  The field retest will show whether this was the
	; observed failure or only a latent repeat-TX bug.
	LD	B,TX_CLEAR_TRIES
.CLEAR_STATUS
	LD	A,TX_STATUS_BITS
	LD	(IX+RTL_ISR_OFF),A
	LD	A,(IX+RTL_ISR_OFF)
	AND	TX_STATUS_BITS
	JR	Z,.STATUS_CLEAR
	DJNZ	.CLEAR_STATUS
	LD	A,TX_ERR_STALE_ISR
	LD	(TX_LAST_STAGE),A
	CALL	CAPTURE_TX_STATE
	CALL	TX_COUNT_FAIL
	SCF
	RET
.STATUS_CLEAR
	; Capture the medium actually selected and duplex configuration at the
	; physical TX boundary.  Page 3 is read-only here; restore page 0 before
	; issuing the single TXP command.
	CALL	CAPTURE_TX_PHY_PRE
	; TXP is an edge-like command and MUST be written exactly once.
	; Do not re-issue it when an immediate CR/ISR read has not yet
	; exposed TXP/PTX: on real hardware those reads can lag, and the
	; old three-try "acceptance" probe produced three ARP frames and
	; could disturb an in-progress unicast transmission.  WAIT_PTX
	; proves acceptance by observing a new PTX/TXE; no event -> E4.
	LD	(IX+RTL_CR_OFF),CR_PAGE0_START | CR_TXP
	LD	A,TX_STAGE_ARMED
	LD	(TX_LAST_STAGE),A
	JP	WAIT_PTX
	ENDIF
	ENDIF


; ------------------------------------------------------
; VERIFY_TX_PREFIX: compare the first min(BC,42) bytes of
; packet RAM at RTL_TPSR_INIT*256 with the caller's source buffer.
; A short read-back detects corrupted Ethernet/IP/ARP headers
; without doubling the ISA-open time for a maximum-size frame.
;   In: HL = source, BC = full frame length.
;   Out: CF=0 identical + RDC; CF=1 mismatch/RDC timeout.
; ------------------------------------------------------
VERIFY_TX_PREFIX
	LD	A,B
	OR	A
	JR	NZ,.CAP_LENGTH
	LD	A,C
	CP	TX_VERIFY_PREFIX + 1
	JR	C,.HAVE_LENGTH
.CAP_LENGTH
	LD	BC,TX_VERIFY_PREFIX
.HAVE_LENGTH
	LD	DE,TX_VERIFY_BUF
	LD	IX,(RTL_BASE_PTR)
	LD	(IX+RTL_CR_OFF),CR_PAGE0_START
	LD	(IX+RTL_ISR_OFF),ISR_RDC
	LD	(IX+RTL_RBCR0_OFF),C
	LD	(IX+RTL_RBCR1_OFF),B
	LD	(IX+RTL_RSAR0_OFF),0
	LD	A,(RTL_TPSR_PAGE)
	LD	(IX+RTL_RSAR1_OFF),A
	LD	(IX+RTL_CR_OFF),CR_DMA_READ
	CALL	DMA_SETTLE
.COMPARE
	LD	A,(IX+RTL_DATA_OFF)
	LD	(DE),A
	INC	DE
	CP	(HL)
	JR	NZ,.MISMATCH
	INC	HL
	DEC	BC
	LD	A,B
	OR	C
	JR	NZ,.COMPARE
	LD	BC,RTL_RDC_LOOPS
.WAIT_RDC
	LD	A,(IX+RTL_ISR_OFF)
	AND	ISR_RDC
	JR	NZ,.OK
	DEC	BC
	LD	A,B
	OR	C
	JR	NZ,.WAIT_RDC
	LD	(IX+RTL_CR_OFF),CR_DMA_ABORT
	SCF
	RET
.MISMATCH
	LD	(IX+RTL_CR_OFF),CR_DMA_ABORT
	LD	(IX+RTL_ISR_OFF),ISR_RDC
	SCF
	RET
.OK
	LD	(IX+RTL_ISR_OFF),ISR_RDC
	LD	(IX+RTL_CR_OFF),CR_DMA_ABORT
	OR	A
	RET


; ------------------------------------------------------
; CAPTURE_TX_STATE: snapshot page-0 TX status without printing.
; Requires ISA open; capture-then-print discipline applies.
; ------------------------------------------------------
CAPTURE_TX_STATE
	LD	IX,(RTL_BASE_PTR)
	; SEND_FRAME/WAIT_PTX always operate on page 0.  Read CR before
	; anything else and do not rewrite it here: on a busy timeout a
	; write without TXP would destroy the state we are diagnosing.
	LD	A,(IX+RTL_CR_OFF)
	LD	(TX_LAST_CR),A
	LD	A,(IX+RTL_ISR_OFF)
	LD	(TX_LAST_ISR),A
	LD	A,(IX+RTL_TSR_OFF)
	LD	(TX_LAST_TSR),A
	LD	A,(IX+RTL_NCR_OFF)
	LD	(TX_LAST_NCR),A
	; Page-0 offsets 01/02 are read-side CLDA0/CLDA1.  Capture the raw
	; local-DMA address for diagnostics only.  It is shared with local
	; receive activity and is not a TX byte counter; traffic arriving
	; before this snapshot can move it away from TPSR + TBCR.
	LD	A,(IX+RTL_PSTART_OFF)
	LD	(TX_LAST_CLDA + 0),A
	LD	A,(IX+RTL_PSTOP_OFF)
	LD	(TX_LAST_CLDA + 1),A
	RET


; ------------------------------------------------------
; CAPTURE_TX_PHY_PRE / POST: read RTL8019AS CONFIG0 and
; CONFIG3 around TXP.  These snapshots distinguish a stable
; UTP/half-duplex configuration from TP/CX auto-detect changing
; medium while the frame is being transmitted.  Requires ISA open;
; no DSS calls, no EEPROM writes.  Transmission is not active when
; either routine is called, so changing CR page bits is safe.
; EXE builds only: UNETRTL.DLL reports nothing but stage/ISR/TSR/CR
; (CAPTURE_DIAG), so there these reads were pure page switching on
; the TX path -- and without an ID probe it visited page 3 on clones.
; ------------------------------------------------------
	IFNDEF	UNET_DLL
CAPTURE_TX_PHY_PRE
	LD	IX,(RTL_BASE_PTR)
	; Page 2 exposes the write-only-on-page-0 TPSR value.  Capture it at
	; the exact TX boundary so PTX cannot hide transmission from a stale or
	; corrupted packet-RAM page.  Page 2 is plain DP8390, so this part runs
	; on every chip.
	LD	(IX+RTL_CR_OFF),CR_PAGE2_START
	LD	A,(IX+RTL_TPSR_OFF)
	LD	(TX_LAST_TPSR),A
	; The CONFIG registers below live on Realtek's page 3.  A DP8390
	; clone has no such page -- a UM9003 mirrors page 1 there, so the
	; "PHY" figures would be MAC bytes -- and the caller already marked
	; them invalid (0xFF) for the app to print as n/a.  Nothing is read
	; and no page is selected on such a chip.  Either way the return to
	; page 0 is read back before the caller's TXP write.
	LD	A,(RTL_CHIP_KIND)
	CP	RTL_CHIP_CLONE
	JR	Z,.PAGE0
	LD	(IX+RTL_CR_OFF),CR_PAGE3_START
	LD	A,(IX+RTL_CONFIG0_OFF)
	LD	(TX_CFG0_PRE),A
	LD	A,(IX+RTL_CONFIG3_OFF)
	LD	(TX_CFG3_PRE),A
.PAGE0
	LD	A,CR_PAGE0_START
	JP	SELECT_PAGE

CAPTURE_TX_PHY_POST
	LD	A,(RTL_CHIP_KIND)	; page 3 is Realtek-only, see _PRE
	CP	RTL_CHIP_CLONE
	RET	Z
	LD	IX,(RTL_BASE_PTR)
	LD	(IX+RTL_CR_OFF),CR_PAGE3_START
	LD	A,(IX+RTL_CONFIG0_OFF)
	LD	(TX_CFG0_POST),A
	LD	A,(IX+RTL_CONFIG3_OFF)
	LD	(TX_CFG3_POST),A
	; Verified: WAIT_PTX's next write is ISR, which on page 3 is the
	; Realtek TEST register.
	LD	A,CR_PAGE0_START
	JP	SELECT_PAGE
	ENDIF


; ------------------------------------------------------
; RING_HAS_PACKET: ZF=1 if RX ring is empty (BNRY+1==CURR).
; ------------------------------------------------------
	IFDEF USE_RTL_RING_HAS_PACKET
RING_HAS_PACKET
	LD	IX,(RTL_BASE_PTR)
	; Overflow handling contract.  When CURR catches BNRY the
	; DP8390/RTL8019AS latches ISR.OVW and HALTS the receive engine:
	; no further frame is stored until the documented stop/restart
	; recovery runs.  Frames already stored in the ring stay readable
	; (remote DMA is independent of the halted receive DMA), so the
	; correct order is DRAIN FIRST, RECOVER LAST:
	;   ring non-empty -> report "has packet" even with OVW latched;
	;                     the callers read the queued frames out.
	;   ring empty + OVW -> run RECOVER_OVERFLOW now, report empty.
	; Recovering before the drain (the old order) would flush frames
	; that were stored intact, turning every overflow into a full
	; in-flight-window loss and an RTO stall.
	;
	; READ_PACKET deliberately does NOT clear ISR.OVW: an overflow
	; that latches DURING a drain (burst arriving while a slow 8-bit
	; remote-DMA read is in progress -- the common case) must survive
	; until this routine sees the ring go empty.  Blind-clearing the
	; latch there skipped the recovery and left the receiver deaf
	; for good: transfers died mid-file with "code 0x02 ovw 0x00/01",
	; an empty ring and ISR=00 -- the NIC was halted and nobody knew.
	;
	; BNRY comes from the driver's shadow, not the chip: a stray read
	; that happened to land inside the ring would send READ_PACKET to
	; the wrong page (see RTL_BNRY_SHADOW in memmap.inc).
	LD	A,(RTL_BNRY_SHADOW)
	INC	A
	LD	D,A
	LD	A,(RTL_PSTOP_PAGE)
	CP	D
	JR	C,.WRAP
	JR	Z,.WRAP
	LD	A,D
	JR	.NW2
.WRAP
	LD	A,(RTL_PSTART_PAGE)
.NW2
	LD	B,A
	; CURR lives on page 1.  Both page switches are read back: a lost
	; switch to page 1 would return a page-0 register as CURR, a lost
	; switch back would leave ISR reads below (and the caller's) on
	; page 1.  CURR is read twice and must agree -- NICREG showed a
	; missed read cycle returning a ring page number, which passes the
	; range check and would make an empty ring look non-empty.  Any
	; failure reports "ring empty": the caller ticks with the window
	; closed and polls again.
	LD	A,CR_PAGE1_START
	CALL	SELECT_PAGE
	LD	C,0xFF			; out of range: page 1 not confirmed
	JR	C,.PAGE0
	LD	C,(IX+RTL_CURR_OFF)
	LD	A,(IX+RTL_CURR_OFF)
	CP	C
	JR	Z,.PAGE0
	LD	C,0xFF			; the two reads disagree
.PAGE0
	LD	A,CR_PAGE0_START
	CALL	SELECT_PAGE
	JR	C,.GLITCH
	; Validate CURR: on marginal silicon a register read can float to
	; 0xFF (undriven ISA bus); an out-of-range CURR is such a glitch.
	LD	A,C
	CALL	VALID_RX_PAGE_A
	JR	C,.GLITCH
	LD	A,C
	CP	B
	RET	NZ			; frames queued -> drain before any recovery
	; Ring empty.  If an overflow is latched the receive engine is
	; halted and will never store another frame -- restart it now.
	; ISR == 0xFF is a floating-bus glitch read (all latched bits set
	; incl. RST is implausible during normal RX), not a real overflow
	; -- skip recovery so a glitch does not trigger a needless
	; stop/restart.
	LD	A,(IX+RTL_ISR_OFF)
	CP	0xFF
	JR	Z,.GLITCH
	AND	ISR_OVW
	JR	Z,.EMPTY
	; Confirm with a second read before operating: on a marginal
	; 8-bit ISA bus a single read can float a phantom bit, and a
	; needless stop/restart is exactly the kind of clone-sensitive
	; surgery this path must not perform by accident.
	LD	A,(IX+RTL_ISR_OFF)
	CP	0xFF
	JR	Z,.GLITCH
	AND	ISR_OVW
	CALL	NZ,RECOVER_OVERFLOW
.EMPTY
	XOR	A			; ZF=1: ring empty
	RET
.GLITCH
	; Impossible register read (floating 0xFF): report ring empty.
	XOR	A
	RET

; ------------------------------------------------------
; RECOVER_OVERFLOW: DP8390/RTL8019AS RX-ring overflow recovery.
; Follows the National DP8390 datasheet sequence EXACTLY -- the
; order matters on strict clones.  The RTL8019AS forgives
; liberties (clearing OVW while stopped, rewriting CURR); a
; classic DP8390-compatible does not, and restarts with a dead
; receive engine ("recovery ran once, then silence forever"):
;   0. RCR = monitor + one max-frame time: the DP8390 erratum
;      says STP during an ACTIVE reception leaves the chip in an
;      undefined state.  After our drain-first policy the 8019
;      may have resumed receiving on its own (space freed as
;      BNRY advanced, the OVW latch is then stale), so a frame
;      can be mid-wire right here -- and STP into it produced
;      the residual "recovery ran once, then deaf" failures.
;      Monitor mode blocks NEW receptions from starting; the
;      2 ms wait (> 1.2 ms max frame @ 10 Mbit) lets a current
;      one finish; only then is STP safe in both worlds
;      (engine halted OR engine alive).
;   1. STOP (STP + abort DMA)
;   2. wait for ISR.RST (poll, ~40 ms cap; not a blind delay)
;   3. RBCR0/1 = 0
;   4. (resend check -- moot: this driver polls TX to completion
;      before every RX wait, no transmit is in progress here)
;   5. TCR = loopback
;   6. START -- the receive state machine resets HERE
;   7. (remove packets -- already done: RING_HAS_PACKET calls
;      this only after the ring is drained, so BNRY/CURR are
;      consistent and MUST NOT be rewritten)
;   8. clear ISR.OVW -- after START, per the datasheet
;   9. TCR = normal; RCR = the app's configured value
; The only lost frames are the ones rejected while OVW/monitor
; was pending; the peer's retransmit recovers those.
; In:  IX = chip base.  Trashes A, B.  Preserves DE, HL.
; ------------------------------------------------------
RECOVER_OVERFLOW
	; Count the event (saturating): a stalled transfer with OVW > 0
	; lost in-flight frames here and is waiting on peer retransmits
	; -- a different diagnosis from OVW = 0 (peer went silent).
	LD	A,(RTL_RX_OVW_COUNT)
	INC	A
	JR	Z,.NO_WRAP
	LD	(RTL_RX_OVW_COUNT),A
.NO_WRAP
	LD	(IX+RTL_RCR_OFF),RCR_MON	; no NEW receptions may start
	CALL	@ISA.ISA_CLOSE
	CALL	UTIL.DELAY_2MS			; > max frame time: current RX finishes
	CALL	@ISA.ISA_OPEN
	LD	IX,(RTL_BASE_PTR)
	LD	(IX+RTL_CR_OFF),CR_PAGE0_STOP	; STP + abort DMA -- safe now
	; Wait for the stop to complete: ISR.RST sets once the NIC has
	; parked its local DMA (datasheet: >= 1.6 ms worst case).  Poll
	; with the ISA window CLOSED between samples (discipline: never
	; delay with the window open); proceed after ~40 ms regardless
	; -- some emulations never model RST.
	LD	B,40
.WAIT_RST
	CALL	@ISA.ISA_CLOSE
	CALL	UTIL.DELAY_1MS
	CALL	@ISA.ISA_OPEN
	LD	IX,(RTL_BASE_PTR)
	LD	A,(IX+RTL_ISR_OFF)
	CP	0xFF				; floating-bus glitch, not a real RST
	JR	Z,.RST_TICK
	AND	ISR_RST
	JR	NZ,.STOPPED
.RST_TICK
	DJNZ	.WAIT_RST
.STOPPED
	LD	(IX+RTL_RBCR0_OFF),0
	LD	(IX+RTL_RBCR1_OFF),0
	; Re-assert BNRY from the shadow (the ring is drained, so this is
	; the value the chip should already hold).  A lost BNRY write on
	; the last commit would otherwise make the restarted receiver see
	; a full ring and overflow again at once.
	LD	A,(RTL_BNRY_SHADOW)
	LD	(IX+RTL_BNRY_OFF),A
	LD	(IX+RTL_TCR_OFF),TCR_LB_INTERNAL	; mask RX across the restart
	LD	(IX+RTL_CR_OFF),CR_PAGE0_START	; receive engine resets on STA
	LD	(IX+RTL_ISR_OFF),0xFF		; clear OVW + latched status AFTER start
	LD	(IX+RTL_TCR_OFF),TCR_NORMAL
	LD	A,(RTL_RCR_SHADOW)
	LD	(IX+RTL_RCR_OFF),A		; leave monitor mode: RX live again
	RET
	ENDIF


; ------------------------------------------------------
; READ_PACKET: read 4-byte RX header at (BNRY+1)<<8, body
; bytes at +4.  Auto-advances BNRY = header.next - 1.
;   In:  HL = header buffer (4 bytes).
;        DE = body buffer.
;        BC = max body length.
;   Out: CF=0 + BC = body length read; CF=1 DMA error.
; ------------------------------------------------------
	IFDEF USE_RTL_READ_PACKET
READ_PACKET
	IFDEF USE_RTL_PEEK_PACKET
	XOR	A
	JR	READ_PACKET_COMMON
PEEK_PACKET
	LD	A,1
READ_PACKET_COMMON
	LD	(.PEEK_MODE),A
	ENDIF
	LD	(.HDR_PTR),HL
	LD	(.BODY_PTR),DE
	LD	(.MAX_LEN),BC
	LD	IX,(RTL_BASE_PTR)
	; Compute hdr_addr = (BNRY+1)<<8 with PSTOP wrap.
	LD	A,(RTL_BNRY_SHADOW)
	INC	A
	LD	D,A
	LD	A,(RTL_PSTOP_PAGE)
	CP	D
	JR	C,.WRAP
	JR	Z,.WRAP
	LD	A,D
	JR	.NW2
.WRAP
	LD	A,(RTL_PSTART_PAGE)
.NW2
	LD	D,A
	LD	E,0
	LD	(.PKT_ADDR),DE
	LD	A,RTL_HDR_RETRIES
	LD	(.HDR_TRIES),A
	; Read 4-byte header.
.READ_HDR
	LD	HL,(.HDR_PTR)
	LD	BC,4
	CALL	DMA_READ
	RET	C
	; Validate RX status and next-page before trusting length.
	LD	HL,(.HDR_PTR)
	LD	A,(HL)			; status
	AND	ISR_PRX
	JP	Z,.BAD_HEADER_RETRY
	INC	HL
	LD	A,(HL)			; next page
	CALL	VALID_RX_PAGE_A
	JP	C,.BAD_HEADER_RETRY
	; body_len_candidate = (hdr.len) - 4.
	LD	HL,(.HDR_PTR)
	INC	HL
	INC	HL
	LD	A,(HL)
	LD	C,A
	INC	HL
	LD	A,(HL)
	LD	B,A
	LD	H,B
	LD	L,C
	LD	BC,4
	OR	A
	SBC	HL,BC
	JP	C,.BAD_HEADER_RETRY
	; Require a plausible Ethernet frame body.  The body length
	; here excludes the DP8390's stored CRC.
	LD	A,H
	OR	A
	JR	NZ,.MIN_OK
	LD	A,L
	CP	14
	JP	C,.BAD_HEADER_RETRY
.MIN_OK
	; Reject frames that do not fit the caller's buffer.  Do not
	; cap silently: a corrupt RX header would make us read from the
	; wrong ring area and poison subsequent protocol parsing.
	LD	BC,(.MAX_LEN)
	LD	A,B
	CP	H
	JP	C,.BAD_HEADER_RETRY
	JR	NZ,.LEN_OK
	LD	A,C
	CP	L
	JP	C,.BAD_HEADER_RETRY
.LEN_OK
	LD	(.BODY_LEN),HL
	; Compute body source address.
	LD	DE,(.PKT_ADDR)
	INC	DE
	INC	DE
	INC	DE
	INC	DE
	LD	(.BODY_ADDR),DE
	IFDEF RTL_SPLIT_READ
	; Split read for TCP direct receive: the head (SPLIT_HEAD bytes, or
	; the whole body of a shorter frame) into the caller's buffer, then
	; the rest wherever TCP.RX_SPLIT_DEST says.  The body starts 4 bytes
	; into its first ring page, so the head never reaches PSTOP.
	LD	HL,(.BODY_LEN)
	LD	BC,SPLIT_HEAD
	OR	A
	SBC	HL,BC			; HL = bytes after the head
	JR	NC,.HEAD_LEN
	ADD	HL,BC
	LD	B,H
	LD	C,L			; short frame: all of it is head
	LD	HL,0
.HEAD_LEN
	PUSH	HL
	LD	HL,(.BODY_PTR)
	CALL	DMA_READ		; DE = body address
	POP	BC
	RET	C
	LD	HL,(.BODY_PTR)
	IFDEF	UNET_DLL
	CALL	@UNET.RX_SPLIT_DEST	; HL = destination, BC = bytes to read
	ELSE
	CALL	@TCP.RX_SPLIT_DEST	; HL = destination, BC = bytes to read
	ENDIF
	LD	DE,(.BODY_ADDR)
	LD	A,E
	ADD	A,SPLIT_HEAD
	LD	E,A
	CALL	RING_READ
	RET	C
	ELSE
	; remaining_in_ring = PSTOP*256 - body_addr.
	LD	A,(RTL_PSTOP_PAGE)
	LD	H,A
	LD	L,0
	OR	A
	SBC	HL,DE
	LD	(.FIRST_LEN),HL
	; Compare remaining vs body_len.
	LD	BC,(.BODY_LEN)
	LD	A,H
	CP	B
	JR	C,.DO_SPLIT
	JR	NZ,.DO_SINGLE
	LD	A,L
	CP	C
	JR	C,.DO_SPLIT
.DO_SINGLE
	LD	BC,(.BODY_LEN)
	LD	DE,(.BODY_ADDR)
	LD	HL,(.BODY_PTR)
	CALL	DMA_READ
	RET	C
	JR	.READ_DONE
.DO_SPLIT
	LD	BC,(.FIRST_LEN)
	LD	DE,(.BODY_ADDR)
	LD	HL,(.BODY_PTR)
	CALL	DMA_READ
	RET	C
	LD	HL,(.BODY_LEN)
	LD	BC,(.FIRST_LEN)
	OR	A
	SBC	HL,BC
	LD	B,H
	LD	C,L
	LD	A,B
	OR	C
	JR	Z,.READ_DONE
	LD	HL,(.BODY_PTR)
	PUSH	BC
	LD	BC,(.FIRST_LEN)
	ADD	HL,BC
	POP	BC
	LD	A,(RTL_PSTART_PAGE)
	LD	D,A
	LD	E,0
	CALL	DMA_READ
	RET	C
	ENDIF
.READ_DONE
	; Advance BNRY = hdr.next - 1, wrap PSTART -> PSTOP-1.
	IFDEF USE_RTL_PEEK_PACKET
	LD	A,(.PEEK_MODE)
	OR	A
	JR	NZ,.RETURN_BODY
	LD	HL,(.HDR_PTR)
	CALL	COMMIT_PACKET
	JR	.RETURN_BODY
	ELSE
	LD	IX,(RTL_BASE_PTR)
	LD	HL,(.HDR_PTR)
	INC	HL
	LD	A,(HL)
	CALL	SET_BNRY_FROM_NEXT_A
	; NEVER clear ISR.OVW here.  An overflow can latch while the
	; slow 8-bit remote-DMA read above is in progress; the latch is
	; the ONLY record that the receive engine is halted.  It must
	; survive until RING_HAS_PACKET drains the ring and runs the
	; stop/restart recovery -- clearing it here left the receiver
	; deaf for the rest of the session.
	LD	(IX+RTL_ISR_OFF),ISR_PRX | ISR_RXE
	LD	A,1
	LD	(RTL_RX_TO_TX_PENDING),A
	ENDIF
.RETURN_BODY
	LD	BC,(.BODY_LEN)
	OR	A
	RET
.BAD_HEADER_RETRY
	LD	HL,.HDR_TRIES
	DEC	(HL)
	JP	NZ,.READ_HDR
.BAD_HEADER
	; Bad status/length usually means a transient remote-DMA read
	; glitch.  Re-reading above handles the transient case.  If the
	; stored next page is sane, drop just this ring slot; otherwise
	; advance BNRY by one page.  Avoid resyncing to CURR here: on
	; real hardware a single bad header read can otherwise discard a
	; whole burst of queued ARP/DHCP replies.
	LD	HL,(.HDR_PTR)
	INC	HL
	LD	A,(HL)
	CALL	VALID_RX_PAGE_A
	JP	C,.DROP_ONE_PAGE
	CALL	SET_BNRY_FROM_NEXT_A
	LD	(IX+RTL_ISR_OFF),ISR_PRX | ISR_RXE	; keep OVW latched (see .READ_DONE)
	SCF
	RET
.DROP_ONE_PAGE
	LD	IX,(RTL_BASE_PTR)
	LD	HL,(.PKT_ADDR)
	LD	A,H
	LD	(RTL_BNRY_SHADOW),A
	LD	(IX+RTL_BNRY_OFF),A
	LD	(IX+RTL_ISR_OFF),ISR_PRX | ISR_RXE	; keep OVW latched (see .READ_DONE)
	SCF
	RET
.HDR_PTR	DW 0
.BODY_PTR	DW 0
.MAX_LEN	DW 0
.PKT_ADDR	DW 0
.BODY_LEN	DW 0
.BODY_ADDR	DW 0
	IFNDEF RTL_SPLIT_READ
.FIRST_LEN	DW 0
	ENDIF
.HDR_TRIES	DB 0
	IFDEF USE_RTL_PEEK_PACKET
.PEEK_MODE	DB 0

; Commit the packet most recently returned by PEEK_PACKET.  The caller keeps
; the four-byte header intact and passes its address in HL.  Until this call,
; BNRY still protects the frame from reuse by the receive DMA engine.
COMMIT_PACKET
	LD	IX,(RTL_BASE_PTR)
	INC	HL
	LD	A,(HL)
	CALL	SET_BNRY_FROM_NEXT_A
	LD	(IX+RTL_ISR_OFF),ISR_PRX | ISR_RXE
	LD	A,1
	LD	(RTL_RX_TO_TX_PENDING),A
	RET
	ENDIF

	IFDEF RTL_SPLIT_READ
	IFNDEF	UNET_DLL
	IFDEF USE_RTL_PEEK_PACKET
	ASSERT 0, "USE_TCP_RX_DIRECT splits READ_PACKET, not PEEK_PACKET"
	ENDIF
	ENDIF
	IF RTL_DMA_SETTLE > 0
	ASSERT 0, "USE_TCP_RX_DIRECT needs the fast remote-DMA path"
	ENDIF
; Bytes READ_PACKET reads into the caller's buffer before asking
; TCP.RX_SPLIT_DEST: Ethernet + IPv4 + TCP headers without options.
SPLIT_HEAD	EQU 14 + 20 + 20

; ------------------------------------------------------
; RING_READ: remote-DMA read of BC bytes of a received frame, starting
; at ring address DE, into (HL); wraps from PSTOP to PSTART.
;   Out: CF=0 OK (also for BC = 0), CF=1 RDC timeout.
;   Trashes A, BC, DE, HL, IX.
; ------------------------------------------------------
RING_READ
	LD	A,B
	OR	C
	RET	Z
	PUSH	HL
	PUSH	BC
	LD	A,(RTL_PSTOP_PAGE)
	LD	H,A
	LD	L,0
	OR	A
	SBC	HL,DE			; HL = bytes before PSTOP (> 0)
	OR	A
	SBC	HL,BC
	JR	NC,.ONE
	ADD	HL,BC
	LD	B,H
	LD	C,L			; BC = part before PSTOP
	POP	HL
	OR	A
	SBC	HL,BC
	EX	(SP),HL			; (SP) = part after PSTART, HL = dst
	PUSH	HL
	ADD	HL,BC
	EX	(SP),HL			; (SP) = dst of the second part
	CALL	DMA_READ
	POP	HL
	POP	BC
	RET	C
	LD	A,(RTL_PSTART_PAGE)
	LD	D,A
	LD	E,0
	JP	DMA_READ
.ONE
	POP	BC
	POP	HL
	JP	DMA_READ
	ENDIF

; VALID_RX_PAGE_A: CF=0 if A is in [PSTART, PSTOP), CF=1 otherwise.
VALID_RX_PAGE_A
	PUSH	HL
	LD	HL,RTL_PSTART_PAGE
	CP	(HL)
	JR	C,.BAD
	INC	HL
	CP	(HL)
	JR	NC,.BAD
	POP	HL
	OR	A
	RET
.BAD
	POP	HL
	SCF
	RET

; SET_BNRY_FROM_NEXT_A: A = packet next page (or CURR for resync).
; Writes BNRY = A-1, wrapping PSTART -> PSTOP-1, to the chip and
; to RTL_BNRY_SHADOW.  Requires IX = base.
SET_BNRY_FROM_NEXT_A
	DEC	A
	PUSH	HL
	LD	HL,RTL_PSTART_PAGE
	CP	(HL)
	JR	NC,.OK
	INC	HL
	LD	A,(HL)
	DEC	A
.OK
	POP	HL
	LD	(RTL_BNRY_SHADOW),A
	LD	(IX+RTL_BNRY_OFF),A
	RET

	ENDIF

; ------------------------------------------------------
; SELECT_PAGE: write CR = A and read it back; repeat the write
; up to CR_SELECT_TRIES times until page select and STA/STP read
; back as written.  A missed ISA write cycle on a page switch sends
; every following register access to the wrong page (NICREG caught
; a BNRY write landing in PAR2 that way).
;
; The read-back is CONDITIONED by reading another register just
; before it.  A cycle the chip does not answer returns whatever the
; previous cycle left on the data bus -- and immediately after the
; write above that is the very value being looked for, so a chip
; that sat out both cycles used to pass.  The conditioner puts
; something else there.
;
; The read-back is also done twice, because a misdirected read is
; real on this hardware: NICREG measured a UM9003AF answering reads
; from CURR while its receiver was busy, and CURR sits in the ring
; range 0x46..0x5F, which under CR_VERIFY_MASK can look exactly like
; a confirmed page 1.  Two conditioned reads both have to be wrong
; the same way to let a lost CR write through.  The two conditioners
; differ on purpose as well: if one of them happened to match the CR
; value under the mask it would be blind, and both matching is far
; less likely than one.
;
; This was briefly cut back to a single read-back on the suspicion
; that it had cost a sixth of the FTP transfer rate.  It had not:
; one 48 KB download costs 3628 register cycles against 54237
; data-port cycles, and the whole hardening since 244d426 moved the
; register figure by 540.  The throughput "drop" was the transfer
; report rounding a 380 KB file to whole seconds.
;   In:  A = CR value (no TXP, no remote-DMA start); IX = base.
;   Out: CF=0 confirmed; CF=1 not confirmed after all tries.
; Trashes A.  Preserves BC, DE, HL.  ISA open.
; ------------------------------------------------------
CR_SELECT_TRIES	EQU 4
SELECT_PAGE
	PUSH	BC
	LD	C,A
	LD	B,CR_SELECT_TRIES
.TRY
	LD	(IX+RTL_CR_OFF),C
	LD	A,(IX+RTL_PAR0_OFF)	; conditioner: CLDA0 / PAR0 / PSTART
	LD	A,(IX+RTL_CR_OFF)
	XOR	C
	AND	CR_VERIFY_MASK
	JR	NZ,.AGAIN
	LD	A,(IX+RTL_BNRY_OFF)	; conditioner: BNRY / PAR2
	LD	A,(IX+RTL_CR_OFF)
	XOR	C
	AND	CR_VERIFY_MASK		; clears CF
	JR	Z,.DONE
.AGAIN
	DJNZ	.TRY
	SCF
.DONE
	POP	BC
	RET


	ENDMODULE
	ENDIF
