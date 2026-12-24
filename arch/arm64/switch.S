/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because it changes the stack under its caller. arch/include/switch.h, and
 * docs/lld/kernel-layout.md, Switching.
 */

/* x29 and x30 first, as a frame record, then x19 to x28. */
#define	SWITCH_SIZE	96

	.section .text.switch, "ax", %progbits
	.globl	context_switch
	.type	context_switch, %function
context_switch:
	stp	x29, x30, [sp, #-SWITCH_SIZE]!
	stp	x19, x20, [sp, #16]
	stp	x21, x22, [sp, #32]
	stp	x23, x24, [sp, #48]
	stp	x25, x26, [sp, #64]
	stp	x27, x28, [sp, #80]
	mov	x3, sp
	str	x3, [x0]
	mov	sp, x1
	ldp	x19, x20, [sp, #16]
	ldp	x21, x22, [sp, #32]
	ldp	x23, x24, [sp, #48]
	ldp	x25, x26, [sp, #64]
	ldp	x27, x28, [sp, #80]
	ldp	x29, x30, [sp], #SWITCH_SIZE
	mov	x0, x2
	ret
	.size	context_switch, . - context_switch

/* The stack of a thread that has been switched from, made by hand. */
	.globl	thread_prepare
	.type	thread_prepare, %function
thread_prepare:
	sub	x3, x0, #(16 + SWITCH_SIZE)	/* the top words are kept for save_sp */
	adr	x4, thread_start
	stp	xzr, x4, [x3]			/* x29 = 0 ends a backtrace */
	stp	x1, x2, [x3, #16]		/* x19 and x20 */
	stp	xzr, xzr, [x3, #32]
	stp	xzr, xzr, [x3, #48]
	stp	xzr, xzr, [x3, #64]
	stp	xzr, xzr, [x3, #80]
	mov	x0, x3
	ret
	.size	thread_prepare, . - thread_prepare

/* context_switch returns here the first time, with the thread that was left in x0. */
	.type	thread_start, %function
thread_start:
	mov	x1, x20
	blr	x19
	brk	#0				/* entry does not return */
	.size	thread_start, . - thread_start
	.section .note.GNU-stack, "", %progbits
