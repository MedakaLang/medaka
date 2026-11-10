	.build_version macos, 13, 0
	.section	__TEXT,__text,regular,pure_instructions
	.globl	_two_pass                       ; -- Begin function two_pass
	.p2align	2
_two_pass:                              ; @two_pass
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
	add	x20, x0, #8
	mov	x22, x21
LBB0_2:                                 ; =>This Inner Loop Header: Depth=1
	ldr	x0, [x20], #8
	bl	_note
	subs	x22, x22, #1
	b.ne	LBB0_2
; %bb.3:
	mov	x1, x0
	add	x20, x21, #1
	add	x19, x19, x21, lsl #3
LBB0_4:                                 ; =>This Inner Loop Header: Depth=1
	ldr	x0, [x19], #-8
	bl	_cons
	mov	x1, x0
	sub	x20, x20, #1
	cmp	x20, #1
	b.hi	LBB0_4
	b	LBB0_6
LBB0_5:
	mov	w1, #1                          ; =0x1
LBB0_6:
	mov	x0, x1
	ldp	x29, x30, [sp, #32]             ; 16-byte Folded Reload
	ldp	x20, x19, [sp, #16]             ; 16-byte Folded Reload
	ldp	x22, x21, [sp], #48             ; 16-byte Folded Reload
	ret
	.cfi_endproc
                                        ; -- End function
	.globl	_walk_then_last                 ; -- Begin function walk_then_last
	.p2align	2
_walk_then_last:                        ; @walk_then_last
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
	ldr	x20, [x0]
	cmp	x20, #1
	b.lt	LBB1_4
; %bb.1:
	mov	x19, x0
	add	x21, x0, #8
	mov	w1, #1                          ; =0x1
	mov	x22, x20
LBB1_2:                                 ; =>This Inner Loop Header: Depth=1
	ldr	x0, [x21], #8
	bl	_cons
	mov	x1, x0
	subs	x22, x22, #1
	b.ne	LBB1_2
; %bb.3:
	ldr	x0, [x19, x20, lsl #3]
	ldp	x29, x30, [sp, #32]             ; 16-byte Folded Reload
	ldp	x20, x19, [sp, #16]             ; 16-byte Folded Reload
	ldp	x22, x21, [sp], #48             ; 16-byte Folded Reload
	b	_cons
LBB1_4:
	mov	w0, #1                          ; =0x1
	ldp	x29, x30, [sp, #32]             ; 16-byte Folded Reload
	ldp	x20, x19, [sp, #16]             ; 16-byte Folded Reload
	ldp	x22, x21, [sp], #48             ; 16-byte Folded Reload
	ret
	.cfi_endproc
                                        ; -- End function
	.globl	_ptr_forward_then_back          ; -- Begin function ptr_forward_then_back
	.p2align	2
_ptr_forward_then_back:                 ; @ptr_forward_then_back
	.cfi_startproc
; %bb.0:
	ldr	x8, [x0]
	cbz	x8, LBB2_4
; %bb.1:
	stp	x20, x19, [sp, #-32]!           ; 16-byte Folded Spill
	stp	x29, x30, [sp, #16]             ; 16-byte Folded Spill
	add	x29, sp, #16
	.cfi_def_cfa w29, 16
	.cfi_offset w30, -8
	.cfi_offset w29, -16
	.cfi_offset w19, -24
	.cfi_offset w20, -32
	lsl	x19, x8, #3
	add	x20, x0, #8
	mov	w1, #1                          ; =0x1
LBB2_2:                                 ; =>This Inner Loop Header: Depth=1
	ldr	x0, [x20], #8
	bl	_cons
	mov	x1, x0
	subs	x19, x19, #8
	b.ne	LBB2_2
; %bb.3:
	ldur	x0, [x20, #-8]
	ldp	x29, x30, [sp, #16]             ; 16-byte Folded Reload
	ldp	x20, x19, [sp], #32             ; 16-byte Folded Reload
	b	_cons
LBB2_4:
	mov	w0, #1                          ; =0x1
	ret
	.cfi_endproc
                                        ; -- End function
.subsections_via_symbols
