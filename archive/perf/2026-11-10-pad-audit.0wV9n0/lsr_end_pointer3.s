	.file	"lsr_end_pointer3.c"
	.text
	.globl	scan_then_back                  # -- Begin function scan_then_back
	.p2align	4
	.type	scan_then_back,@function
scan_then_back:                         # @scan_then_back
	.cfi_startproc
# %bb.0:
	pushq	%r15
	.cfi_def_cfa_offset 16
	pushq	%r14
	.cfi_def_cfa_offset 24
	pushq	%rbx
	.cfi_def_cfa_offset 32
	.cfi_offset %rbx, -32
	.cfi_offset %r14, -24
	.cfi_offset %r15, -16
	movq	(%rdi), %r15
	testq	%r15, %r15
	jle	.LBB0_1
# %bb.2:
	movq	%rdi, %rbx
	movl	$1, %eax
	xorl	%r14d, %r14d
	.p2align	4
.LBB0_3:                                # =>This Inner Loop Header: Depth=1
	movq	8(%rbx,%r14,8), %rdi
	cmpq	$1, %rdi
	je	.LBB0_7
# %bb.4:                                #   in Loop: Header=BB0_3 Depth=1
	incq	%r14
	movq	%rax, %rsi
	callq	cons@PLT
	cmpq	%r14, %r15
	jne	.LBB0_3
# %bb.5:
	movq	%r15, %r14
	jmp	.LBB0_6
.LBB0_1:
	movl	$1, %eax
	jmp	.LBB0_8
.LBB0_7:
	testq	%r14, %r14
	je	.LBB0_8
.LBB0_6:
	movq	(%rbx,%r14,8), %rdi
	movq	%rax, %rsi
	popq	%rbx
	.cfi_def_cfa_offset 24
	popq	%r14
	.cfi_def_cfa_offset 16
	popq	%r15
	.cfi_def_cfa_offset 8
	jmp	cons@PLT                        # TAILCALL
.LBB0_8:
	.cfi_def_cfa_offset 32
	popq	%rbx
	.cfi_def_cfa_offset 24
	popq	%r14
	.cfi_def_cfa_offset 16
	popq	%r15
	.cfi_def_cfa_offset 8
	retq
.Lfunc_end0:
	.size	scan_then_back, .Lfunc_end0-scan_then_back
	.cfi_endproc
                                        # -- End function
	.globl	scan_step_then_back             # -- Begin function scan_step_then_back
	.p2align	4
	.type	scan_step_then_back,@function
scan_step_then_back:                    # @scan_step_then_back
	.cfi_startproc
# %bb.0:
	pushq	%r15
	.cfi_def_cfa_offset 16
	pushq	%r14
	.cfi_def_cfa_offset 24
	pushq	%rbx
	.cfi_def_cfa_offset 32
	.cfi_offset %rbx, -32
	.cfi_offset %r14, -24
	.cfi_offset %r15, -16
	movq	(%rdi), %r15
	testq	%r15, %r15
	jle	.LBB1_1
# %bb.2:
	movq	%rdi, %rbx
	movl	$1, %eax
	xorl	%r14d, %r14d
	.p2align	4
.LBB1_3:                                # =>This Inner Loop Header: Depth=1
	movq	8(%rbx,%r14,8), %rdi
	cmpq	$1, %rdi
	je	.LBB1_7
# %bb.4:                                #   in Loop: Header=BB1_3 Depth=1
	incq	%r14
	movq	%rax, %rsi
	callq	cons@PLT
	cmpq	%r14, %r15
	jne	.LBB1_3
# %bb.5:
	movq	%r15, %r14
	jmp	.LBB1_6
.LBB1_1:
	movl	$1, %eax
	jmp	.LBB1_8
.LBB1_7:
	testq	%r14, %r14
	je	.LBB1_8
.LBB1_6:
	movq	(%rbx,%r14,8), %rdi
	movq	%rax, %rsi
	popq	%rbx
	.cfi_def_cfa_offset 24
	popq	%r14
	.cfi_def_cfa_offset 16
	popq	%r15
	.cfi_def_cfa_offset 8
	jmp	cons@PLT                        # TAILCALL
.LBB1_8:
	.cfi_def_cfa_offset 32
	popq	%rbx
	.cfi_def_cfa_offset 24
	popq	%r14
	.cfi_def_cfa_offset 16
	popq	%r15
	.cfi_def_cfa_offset 8
	retq
.Lfunc_end1:
	.size	scan_step_then_back, .Lfunc_end1-scan_step_then_back
	.cfi_endproc
                                        # -- End function
	.ident	"Debian clang version 21.1.8 (++20251221033036+2078da43e25a-1~exp1~20251221153213.50)"
	.section	".note.GNU-stack","",@progbits
	.addrsig
