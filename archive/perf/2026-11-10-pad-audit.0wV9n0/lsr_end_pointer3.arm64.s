	.build_version macos, 13, 0
	.section	__TEXT,__text,regular,pure_instructions
	.globl	_scan_then_back                 ; -- Begin function scan_then_back
	.p2align	2
_scan_then_back:                        ; @scan_then_back
	.cfi_startproc
; %bb.0:
	stp	x22, x21, [sp, #-48]!           ; 16-byte Folded Spill
	stp	x20, x19, [sp, #16]             ; 16-byte Folded Spill
	stp	x29, x30, [sp, #32]             ; 16-byte Folded Spill
	add	x29, sp, #32
	.cfi_def_cfa w29, 16
	.cfi_offset w30, -8
	.cfi_offset w29, -16
	.cfi_offset w19, -24
	.cfi_offset w20, -32
	.cfi_offset w21, -40
	.cfi_offset w22, -48
	ldr	x21, [x0]
	cmp	x21, #1
	b.lt	LBB0_5
; %bb.1:
	mov	x19, x0
	mov	x20, #0                         ; =0x0
	add	x22, x0, #8
	mov	w1, #1                          ; =0x1
LBB0_2:                                 ; =>This Inner Loop Header: Depth=1
	ldr	x0, [x22, x20, lsl #3]
	cmp	x0, #1
	b.eq	LBB0_6
; %bb.3:                                ;   in Loop: Header=BB0_2 Depth=1
	add	x20, x20, #1
	bl	_cons
	mov	x1, x0
	cmp	x21, x20
	b.ne	LBB0_2
; %bb.4:
	mov	x20, x21
	b	LBB0_7
LBB0_5:
	mov	w1, #1                          ; =0x1
	b	LBB0_8
LBB0_6:
	cbz	x20, LBB0_8
LBB0_7:
	ldr	x0, [x19, x20, lsl #3]
	ldp	x29, x30, [sp, #32]             ; 16-byte Folded Reload
	ldp	x20, x19, [sp, #16]             ; 16-byte Folded Reload
	ldp	x22, x21, [sp], #48             ; 16-byte Folded Reload
	b	_cons
LBB0_8:
	mov	x0, x1
	ldp	x29, x30, [sp, #32]             ; 16-byte Folded Reload
	ldp	x20, x19, [sp, #16]             ; 16-byte Folded Reload
	ldp	x22, x21, [sp], #48             ; 16-byte Folded Reload
	ret
	.cfi_endproc
                                        ; -- End function
	.globl	_scan_step_then_back            ; -- Begin function scan_step_then_back
	.p2align	2
_scan_step_then_back:                   ; @scan_step_then_back
	.cfi_startproc
; %bb.0:
	stp	x22, x21, [sp, #-48]!           ; 16-byte Folded Spill
	stp	x20, x19, [sp, #16]             ; 16-byte Folded Spill
	stp	x29, x30, [sp, #32]             ; 16-byte Folded Spill
	add	x29, sp, #32
	.cfi_def_cfa w29, 16
	.cfi_offset w30, -8
	.cfi_offset w29, -16
	.cfi_offset w19, -24
	.cfi_offset w20, -32
	.cfi_offset w21, -40
	.cfi_offset w22, -48
	ldr	x21, [x0]
	cmp	x21, #1
	b.lt	LBB1_5
; %bb.1:
	mov	x19, x0
	mov	x20, #0                         ; =0x0
	add	x22, x0, #8
	mov	w1, #1                          ; =0x1
LBB1_2:                                 ; =>This Inner Loop Header: Depth=1
	ldr	x0, [x22, x20, lsl #3]
	cmp	x0, #1
	b.eq	LBB1_6
; %bb.3:                                ;   in Loop: Header=BB1_2 Depth=1
	add	x20, x20, #1
	bl	_cons
	mov	x1, x0
	cmp	x21, x20
	b.ne	LBB1_2
; %bb.4:
	mov	x20, x21
	b	LBB1_7
LBB1_5:
	mov	w1, #1                          ; =0x1
	b	LBB1_8
LBB1_6:
	cbz	x20, LBB1_8
LBB1_7:
	ldr	x0, [x19, x20, lsl #3]
	ldp	x29, x30, [sp, #32]             ; 16-byte Folded Reload
	ldp	x20, x19, [sp, #16]             ; 16-byte Folded Reload
	ldp	x22, x21, [sp], #48             ; 16-byte Folded Reload
	b	_cons
LBB1_8:
	mov	x0, x1
	ldp	x29, x30, [sp, #32]             ; 16-byte Folded Reload
	ldp	x20, x19, [sp, #16]             ; 16-byte Folded Reload
	ldp	x22, x21, [sp], #48             ; 16-byte Folded Reload
	ret
	.cfi_endproc
                                        ; -- End function
.subsections_via_symbols
