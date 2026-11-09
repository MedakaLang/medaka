/* Linux x86-64 SysV test bridge. The C helper sees the managed caller's RSP. */
.text
.globl allocate
.type allocate,@function
allocate:
  leaq 8(%rsp), %rsi
  movq (%rsp), %rdx
  jmp allocate_c
.size allocate,.-allocate

.globl poll
.type poll,@function
poll:
  leaq 8(%rsp), %rdi
  movq (%rsp), %rsi
  jmp poll_c
.size poll,.-poll

.globl invoke
.type invoke,@function
invoke:
  subq $8, %rsp
  movq %rsp, boundary_sp(%rip)
  movq %rdi, %rax
  movq %rsi, %rdi
  call *%rax
  addq $8, %rsp
  ret
.size invoke,.-invoke
.section .note.GNU-stack,"",@progbits
