/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because it changes the stack under the code that runs.
 * docs/lld/kernel-layout.md, "Switching"; arch/include/switch.h.
 */

/* ra and s0 to s11, and 8 bytes so that sp stays aligned to 16. */
#define	SWITCH_SIZE	112

	.section .text.context_switch, "ax", @progbits
	.balign	4
	.globl	context_switch
	.hidden	context_switch
	.type	context_switch, @function
context_switch:
	addi	sp, sp, -SWITCH_SIZE
	sd	ra, 0(sp)
	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11
	sd	s\n, (8 + \n * 8)(sp)
	.endr
	/*
	 * Ends a reservation of the thread that is left, so that no other can use it: a hart
	 * need not notice its own stores. The word is about to be written anyway. QEMU does
	 * not check this.
	 */
	sc.d	zero, zero, (a0)
	sd	sp, 0(a0)
	mv	sp, a1
	ld	ra, 0(sp)
	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11
	ld	s\n, (8 + \n * 8)(sp)
	.endr
	addi	sp, sp, SWITCH_SIZE
	mv	a0, a2
	ret
	.size	context_switch, . - context_switch

	/* a0: stack_top, a1: entry, a2: argument. */
	.section .text.thread_prepare, "ax", @progbits
	.balign	4
	.globl	thread_prepare
	.hidden	thread_prepare
	.type	thread_prepare, @function
thread_prepare:
	andi	a0, a0, -16
	addi	a0, a0, -(16 + SWITCH_SIZE)	/* the top words are kept for save_sp */
	lla	t0, thread_start
	sd	t0, 0(a0)
	sd	zero, 8(a0)		/* s0: a backtrace ends at entry */
	sd	a1, 16(a0)		/* s1 */
	sd	a2, 24(a0)		/* s2 */
	.irp	n, 3, 4, 5, 6, 7, 8, 9, 10, 11
	sd	zero, (8 + \n * 8)(a0)
	.endr
	ret
	.size	thread_prepare, . - thread_prepare

	/* Where the first switch to a new stack returns to. a0 is the thread that was left. */
	.type	thread_start, @function
thread_start:
	mv	a1, s2
	jalr	s1
	unimp				/* entry must not return */
	.size	thread_start, . - thread_start
	.section .note.GNU-stack, "", @progbits
