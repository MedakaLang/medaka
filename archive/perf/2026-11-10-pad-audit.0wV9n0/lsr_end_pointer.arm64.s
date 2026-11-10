	.build_version macos, 13, 0
	.section	__TEXT,__text,regular,pure_instructions
	.globl	_arr_to_list                    ; -- Begin function arr_to_list
	.p2align	2
_arr_to_list:                           ; @arr_to_list
	.cfi_startproc
; %bb.0:
	ldr	x8, [x0]
	cmp	x8, #1
	b.lt	LBB0_4
; %bb.1:
	stp	x20, x19, [sp, #-32]!           ; 16-byte Folded Spill
	stp	x29, x30, [sp, #16]             ; 16-byte Folded Spill
	add	x29, sp, #16
	.cfi_def_cfa w29, 16
	.cfi_offset w30, -8
	.cfi_offset w29, -16
	.cfi_offset w19, -24
	.cfi_offset w20, -32
	add	x19, x8, #1
	add	x20, x0, x8, lsl #3
	mov	w1, #1                          ; =0x1
LBB0_2:                                 ; =>This Inner Loop Header: Depth=1
	ldr	x0, [x20], #-8
	bl	_cons
	mov	x1, x0
	sub	x19, x19, #1
	cmp	x19, #1
	b.hi	LBB0_2
; %bb.3:
	ldp	x29, x30, [sp, #16]             ; 16-byte Folded Reload
	ldp	x20, x19, [sp], #32             ; 16-byte Folded Reload
	mov	x0, x1
	ret
LBB0_4:
	mov	w1, #1                          ; =0x1
	mov	x0, x1
	ret
	.cfi_endproc
                                        ; -- End function
	.globl	_arr_rev_list                   ; -- Begin function arr_rev_list
	.p2align	2
_arr_rev_list:                          ; @arr_rev_list
	.cfi_startproc
; %bb.0:
	stp	x20, x19, [sp, #-32]!           ; 16-byte Folded Spill
	stp	x29, x30, [sp, #16]             ; 16-byte Folded Spill
	add	x29, sp, #16
	.cfi_def_cfa w29, 16
	.cfi_offset w30, -8
	.cfi_offset w29, -16
	.cfi_offset w19, -24
	.cfi_offset w20, -32
	ldr	x19, [x0]
	cmp	x19, #1
	b.lt	LBB1_3
; %bb.1:
	add	x20, x0, #8
	mov	w1, #1                          ; =0x1
LBB1_2:                                 ; =>This Inner Loop Header: Depth=1
	ldr	x0, [x20], #8
	bl	_cons
	mov	x1, x0
	subs	x19, x19, #1
	b.ne	LBB1_2
	b	LBB1_4
LBB1_3:
	mov	w1, #1                          ; =0x1
LBB1_4:
	mov	x0, x1
	ldp	x29, x30, [sp, #16]             ; 16-byte Folded Reload
	ldp	x20, x19, [sp], #32             ; 16-byte Folded Reload
	ret
	.cfi_endproc
                                        ; -- End function
	.globl	_bytes_to_list                  ; -- Begin function bytes_to_list
	.p2align	2
_bytes_to_list:                         ; @bytes_to_list
	.cfi_startproc
; %bb.0:
	ldr	x8, [x0, #8]
	cmp	x8, #1
	b.lt	LBB2_4
; %bb.1:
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
	add	x19, x8, #1
	add	x8, x8, x0
	add	x20, x8, #15
	mov	w21, #1                         ; =0x1
	mov	w1, #1                          ; =0x1
LBB2_2:                                 ; =>This Inner Loop Header: Depth=1
	ldrb	w8, [x20], #-1
	orr	x0, x21, x8, lsl #1
	bl	_cons
	mov	x1, x0
	sub	x19, x19, #1
	cmp	x19, #1
	b.hi	LBB2_2
; %bb.3:
	ldp	x29, x30, [sp, #32]             ; 16-byte Folded Reload
	ldp	x20, x19, [sp, #16]             ; 16-byte Folded Reload
	ldp	x22, x21, [sp], #48             ; 16-byte Folded Reload
	mov	x0, x1
	ret
LBB2_4:
	mov	w1, #1                          ; =0x1
	mov	x0, x1
	ret
	.cfi_endproc
                                        ; -- End function
	.globl	_arr_to_list_ptr                ; -- Begin function arr_to_list_ptr
	.p2align	2
_arr_to_list_ptr:                       ; @arr_to_list_ptr
	.cfi_startproc
; %bb.0:
	ldr	x8, [x0]
	cbz	x8, LBB3_4
; %bb.1:
	stp	x20, x19, [sp, #-32]!           ; 16-byte Folded Spill
	stp	x29, x30, [sp, #16]             ; 16-byte Folded Spill
	add	x29, sp, #16
	.cfi_def_cfa w29, 16
	.cfi_offset w30, -8
	.cfi_offset w29, -16
	.cfi_offset w19, -24
	.cfi_offset w20, -32
	mov	x19, x0
	lsl	x20, x8, #3
	mov	w1, #1                          ; =0x1
LBB3_2:                                 ; =>This Inner Loop Header: Depth=1
	ldr	x0, [x19, x20]
	bl	_cons
	mov	x1, x0
	subs	x20, x20, #8
	b.ne	LBB3_2
; %bb.3:
	ldp	x29, x30, [sp, #16]             ; 16-byte Folded Reload
	ldp	x20, x19, [sp], #32             ; 16-byte Folded Reload
	mov	x0, x1
	ret
LBB3_4:
	mov	w1, #1                          ; =0x1
	mov	x0, x1
	ret
	.cfi_endproc
                                        ; -- End function
.subsections_via_symbols
