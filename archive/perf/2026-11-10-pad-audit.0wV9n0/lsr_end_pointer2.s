	.file	"lsr_end_pointer2.c"
	.text
	.globl	two_pass                        # -- Begin function two_pass
	.p2align	4
	.type	two_pass,@function
two_pass:                               # @two_pass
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
	movq	(%rdi), %r14
	testq	%r14, %r14
	jle	.LBB0_1
# %bb.2:
	movq	%rdi, %rbx
	xorl	%r15d, %r15d
	.p2align	4
.LBB0_3:                                # =>This Inner Loop Header: Depth=1
	movq	8(%rbx,%r15,8), %rdi
	incq	%r15
	callq	note@PLT
	cmpq	%r15, %r14
	jne	.LBB0_3
# %bb.4:
	incq	%r14
	.p2align	4
.LBB0_5:                                # =>This Inner Loop Header: Depth=1
	movq	-8(%rbx,%r14,8), %rdi
	movq	%rax, %rsi
	callq	cons@PLT
	decq	%r14
	cmpq	$1, %r14
	ja	.LBB0_5
	jmp	.LBB0_6
.LBB0_1:
	movl	$1, %eax
.LBB0_6:
	popq	%rbx
	.cfi_def_cfa_offset 24
	popq	%r14
	.cfi_def_cfa_offset 16
	popq	%r15
	.cfi_def_cfa_offset 8
	retq
.Lfunc_end0:
	.size	two_pass, .Lfunc_end0-two_pass
	.cfi_endproc
                                        # -- End function
	.globl	walk_then_last                  # -- Begin function walk_then_last
	.p2align	4
	.type	walk_then_last,@function
walk_then_last:                         # @walk_then_last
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
	movq	(%rdi), %r14
	testq	%r14, %r14
	jle	.LBB1_4
# %bb.1:
	movq	%rdi, %rbx
	movl	$1, %eax
	xorl	%r15d, %r15d
	.p2align	4
.LBB1_2:                                # =>This Inner Loop Header: Depth=1
	movq	8(%rbx,%r15,8), %rdi
	incq	%r15
	movq	%rax, %rsi
	callq	cons@PLT
	cmpq	%r15, %r14
	jne	.LBB1_2
# %bb.3:
	movq	(%rbx,%r14,8), %rdi
	movq	%rax, %rsi
	popq	%rbx
	.cfi_def_cfa_offset 24
	popq	%r14
	.cfi_def_cfa_offset 16
	popq	%r15
	.cfi_def_cfa_offset 8
	jmp	cons@PLT                        # TAILCALL
.LBB1_4:
	.cfi_def_cfa_offset 32
	movl	$1, %eax
	popq	%rbx
	.cfi_def_cfa_offset 24
	popq	%r14
	.cfi_def_cfa_offset 16
	popq	%r15
	.cfi_def_cfa_offset 8
	retq
.Lfunc_end1:
	.size	walk_then_last, .Lfunc_end1-walk_then_last
	.cfi_endproc
                                        # -- End function
	.globl	ptr_forward_then_back           # -- Begin function ptr_forward_then_back
	.p2align	4
	.type	ptr_forward_then_back,@function
ptr_forward_then_back:                  # @ptr_forward_then_back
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
	movq	(%rdi), %r14
	testq	%r14, %r14
	je	.LBB2_4
# %bb.1:
	movq	%rdi, %rbx
	shlq	$3, %r14
	movl	$1, %eax
	xorl	%r15d, %r15d
	.p2align	4
.LBB2_2:                                # =>This Inner Loop Header: Depth=1
	movq	8(%rbx,%r15), %rdi
	movq	%rax, %rsi
	callq	cons@PLT
	addq	$8, %r15
	cmpq	%r15, %r14
	jne	.LBB2_2
# %bb.3:
	movq	(%rbx,%r15), %rdi
	movq	%rax, %rsi
	popq	%rbx
	.cfi_def_cfa_offset 24
	popq	%r14
	.cfi_def_cfa_offset 16
	popq	%r15
	.cfi_def_cfa_offset 8
	jmp	cons@PLT                        # TAILCALL
.LBB2_4:
	.cfi_def_cfa_offset 32
	movl	$1, %eax
	popq	%rbx
	.cfi_def_cfa_offset 24
	popq	%r14
	.cfi_def_cfa_offset 16
	popq	%r15
	.cfi_def_cfa_offset 8
	retq
.Lfunc_end2:
	.size	ptr_forward_then_back, .Lfunc_end2-ptr_forward_then_back
	.cfi_endproc
                                        # -- End function
	.ident	"Debian clang version 21.1.8 (++20251221033036+2078da43e25a-1~exp1~20251221153213.50)"
	.section	".note.GNU-stack","",@progbits
	.addrsig
