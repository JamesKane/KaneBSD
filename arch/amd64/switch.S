/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because it changes the stack under the code that called it (switch.h).
 */
	.section .text.context_switch, "ax", @progbits
	.globl	context_switch
	.type	context_switch, @function
/* %rdi: save_sp, %rsi: new_sp, %rdx: previous. */
context_switch:
	pushq	%rbp
	pushq	%rbx
	pushq	%r12
	pushq	%r13
	pushq	%r14
	pushq	%r15
	movq	%rsp, (%rdi)
	movq	%rsi, %rsp
	popq	%r15
	popq	%r14
	popq	%r13
	popq	%r12
	popq	%rbx
	popq	%rbp
	movq	%rdx, %rax
	retq
	.size	context_switch, . - context_switch

/*
 * %rdi: stack_top, aligned to 16, %rsi: entry, %rdx: argument. Writes what context_switch
 * pops, so that it returns into thread_start with the stack aligned as at any call.
 */
	.section .text.thread_prepare, "ax", @progbits
	.globl	thread_prepare
	.type	thread_prepare, @function
thread_prepare:
	movq	$0, -8(%rdi)		/* the word for save_sp */
	movq	$0, -16(%rdi)
	leaq	thread_start(%rip), %rax
	movq	%rax, -24(%rdi)
	movq	$0, -32(%rdi)		/* %rbp */
	movq	$0, -40(%rdi)		/* %rbx */
	movq	%rsi, -48(%rdi)		/* %r12 */
	movq	%rdx, -56(%rdi)		/* %r13 */
	movq	$0, -64(%rdi)
	movq	$0, -72(%rdi)
	leaq	-72(%rdi), %rax
	retq
	.size	thread_prepare, . - thread_prepare

	.section .text.thread_start, "ax", @progbits
	.type	thread_start, @function
thread_start:
	movq	%rax, %rdi		/* the thread that was left */
	movq	%r13, %rsi
	xorl	%ebp, %ebp		/* a backtrace ends here */
	callq	*%r12
	ud2
	.size	thread_start, . - thread_start
	.section .note.GNU-stack, "", @progbits
