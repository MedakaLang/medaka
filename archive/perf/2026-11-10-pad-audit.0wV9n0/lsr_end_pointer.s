	.file	"lsr_end_pointer.c"
	.text
	.globl	arr_to_list                     # -- Begin function arr_to_list
	.p2align	4
	.type	arr_to_list,@function
arr_to_list:                            # @arr_to_list
	.cfi_startproc
# %bb.0:
	pushq	%r14
	.cfi_def_cfa_offset 16
	pushq	%rbx
	.cfi_def_cfa_offset 24
	pushq	%rax
	.cfi_def_cfa_offset 32
	.cfi_offset %rbx, -24
	.cfi_offset %r14, -16
	movq	(%rdi), %r14
	testq	%r14, %r14
	jle	.LBB0_1
# %bb.3:
	movq	%rdi, %rbx
	incq	%r14
	movl	$1, %eax
	.p2align	4
.LBB0_4:                                # =>This Inner Loop Header: Depth=1
	movq	-8(%rbx,%r14,8), %rdi
	movq	%rax, %rsi
	callq	cons@PLT
	decq	%r14
	cmpq	$1, %r14
	ja	.LBB0_4
	jmp	.LBB0_2
.LBB0_1:
	movl	$1, %eax
.LBB0_2:
	addq	$8, %rsp
	.cfi_def_cfa_offset 24
	popq	%rbx
	.cfi_def_cfa_offset 16
	popq	%r14
	.cfi_def_cfa_offset 8
	retq
.Lfunc_end0:
	.size	arr_to_list, .Lfunc_end0-arr_to_list
	.cfi_endproc
                                        # -- End function
	.globl	arr_rev_list                    # -- Begin function arr_rev_list
	.p2align	4
	.type	arr_rev_list,@function
arr_rev_list:                           # @arr_rev_list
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
	jle	.LBB1_1
# %bb.3:
	movq	%rdi, %rbx
	movl	$1, %eax
	xorl	%r15d, %r15d
	.p2align	4
.LBB1_4:                                # =>This Inner Loop Header: Depth=1
	movq	8(%rbx,%r15,8), %rdi
	incq	%r15
	movq	%rax, %rsi
	callq	cons@PLT
	cmpq	%r15, %r14
	jne	.LBB1_4
	jmp	.LBB1_2
.LBB1_1:
	movl	$1, %eax
.LBB1_2:
	popq	%rbx
	.cfi_def_cfa_offset 24
	popq	%r14
	.cfi_def_cfa_offset 16
	popq	%r15
	.cfi_def_cfa_offset 8
	retq
.Lfunc_end1:
	.size	arr_rev_list, .Lfunc_end1-arr_rev_list
	.cfi_endproc
                                        # -- End function
	.globl	bytes_to_list                   # -- Begin function bytes_to_list
	.p2align	4
	.type	bytes_to_list,@function
bytes_to_list:                          # @bytes_to_list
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
	movq	8(%rdi), %r14
	testq	%r14, %r14
	jle	.LBB2_1
# %bb.3:
	movq	%rdi, %rbx
	movl	$1, %eax
	.p2align	4
.LBB2_4:                                # =>This Inner Loop Header: Depth=1
	leaq	-1(%r14), %r15
	movzbl	15(%rbx,%r14), %ecx
	leaq	1(,%rcx,2), %rdi
	movq	%rax, %rsi
	callq	cons@PLT
	cmpq	$1, %r14
	movq	%r15, %r14
	ja	.LBB2_4
	jmp	.LBB2_2
.LBB2_1:
	movl	$1, %eax
.LBB2_2:
	popq	%rbx
	.cfi_def_cfa_offset 24
	popq	%r14
	.cfi_def_cfa_offset 16
	popq	%r15
	.cfi_def_cfa_offset 8
	retq
.Lfunc_end2:
	.size	bytes_to_list, .Lfunc_end2-bytes_to_list
	.cfi_endproc
                                        # -- End function
	.globl	arr_to_list_ptr                 # -- Begin function arr_to_list_ptr
	.p2align	4
	.type	arr_to_list_ptr,@function
arr_to_list_ptr:                        # @arr_to_list_ptr
	.cfi_startproc
# %bb.0:
	pushq	%r14
	.cfi_def_cfa_offset 16
	pushq	%rbx
	.cfi_def_cfa_offset 24
	pushq	%rax
	.cfi_def_cfa_offset 32
	.cfi_offset %rbx, -24
	.cfi_offset %r14, -16
	movq	(%rdi), %r14
	testq	%r14, %r14
	je	.LBB3_1
# %bb.2:
	movq	%rdi, %rbx
	shlq	$3, %r14
	movl	$1, %eax
	.p2align	4
.LBB3_3:                                # =>This Inner Loop Header: Depth=1
	movq	(%rbx,%r14), %rdi
	movq	%rax, %rsi
	callq	cons@PLT
	addq	$-8, %r14
	jne	.LBB3_3
	jmp	.LBB3_4
.LBB3_1:
	movl	$1, %eax
.LBB3_4:
	addq	$8, %rsp
	.cfi_def_cfa_offset 24
	popq	%rbx
	.cfi_def_cfa_offset 16
	popq	%r14
	.cfi_def_cfa_offset 8
	retq
.Lfunc_end3:
	.size	arr_to_list_ptr, .Lfunc_end3-arr_to_list_ptr
	.cfi_endproc
                                        # -- End function
	.ident	"Debian clang version 21.1.8 (++20251221033036+2078da43e25a-1~exp1~20251221153213.50)"
	.section	".note.GNU-stack","",@progbits
	.addrsig
