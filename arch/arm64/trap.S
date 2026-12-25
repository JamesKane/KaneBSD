/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because a trap arrives with every register in use. docs/lld/kernel-layout.md,
 * Traps. trap_enter(frame, kind, on_emergency_stack) gets the frame of trapframe.h.
 *
 * The CPU masks D, A, I and F as it takes an exception, and nothing here opens them. With
 * VHE the _EL1 names are EL2's registers.
 */
#include "arm64.h"
#include "percpu.h"
#include "trapframe.h"

/*
 * Finds a bad stack pointer before anything is written through it, with no free register:
 * sp and x0 change places by an addition and a subtraction, and change back. Bit 14 is set
 * in every stack and clear in its guard. A misaligned sp would fault at the first store.
 * The flags are free to use: they are in SPSR.
 */
.macro	vector number
	.balign	128
	sub	sp, sp, #FRAME_SIZE
	add	sp, sp, x0			/* sp' = sp + x0 */
	sub	x0, sp, x0			/* x0' = sp */
	tbz	x0, #14, overflowed
	tst	x0, #15
	b.ne	misaligned
	sub	x0, sp, x0			/* x0 = sp' - sp */
	sub	sp, sp, x0			/* sp = sp' - x0 */
	stp	x0, x1, [sp, #FRAME_X]
	mov	x1, #\number
	b	save
.endm

.macro	save_from_x2
	stp	x2, x3, [sp, #FRAME_X + 16]
	stp	x4, x5, [sp, #FRAME_X + 32]
	stp	x6, x7, [sp, #FRAME_X + 48]
	stp	x8, x9, [sp, #FRAME_X + 64]
	stp	x10, x11, [sp, #FRAME_X + 80]
	stp	x12, x13, [sp, #FRAME_X + 96]
	stp	x14, x15, [sp, #FRAME_X + 112]
	stp	x16, x17, [sp, #FRAME_X + 128]
	stp	x18, x19, [sp, #FRAME_X + 144]
	stp	x20, x21, [sp, #FRAME_X + 160]
	stp	x22, x23, [sp, #FRAME_X + 176]
	stp	x24, x25, [sp, #FRAME_X + 192]
	stp	x26, x27, [sp, #FRAME_X + 208]
	stp	x28, x29, [sp, #FRAME_X + 224]
	str	x30, [sp, #FRAME_LR]
.endm

	.section .text.trap, "ax", %progbits
	.balign	2048
	.globl	arm64_vectors
	.hidden	arm64_vectors
arm64_vectors:
	/* Synchronous, IRQ, FIQ and SError of: EL1 on SP_EL0, which we never are. */
	vector	0
	vector	1
	vector	2
	vector	3
	/* The kernel. */
	vector	4
	vector	5
	vector	6
	vector	7
	/* A 64-bit program. */
	vector	8
	vector	9
	vector	10
	vector	11
	/* A 32-bit program, which there is none of. */
	vector	12
	vector	13
	vector	14
	vector	15

save:
	save_from_x2
	add	x2, sp, #FRAME_SIZE
	mrs	x3, spsr_el1
	tst	x3, #0xf			/* 0: from a program, at EL0 */
	b.ne	1f
	/* SP_EL0 was the program's stack. In the kernel it is the current thread. */
	mrs	x2, sp_el0
	mrs	x3, tpidr_el1
	ldr	x3, [x3, #PERCPU_THREAD]
	msr	sp_el0, x3
1:
save_state:					/* x1: the kind. x2: the interrupted sp */
	str	x2, [sp, #FRAME_SP]
	mrs	x2, elr_el1
	mrs	x3, spsr_el1
	stp	x2, x3, [sp, #FRAME_ELR]
	mrs	x3, esr_el1
	mrs	x4, far_el1
	stp	x3, x4, [sp, #FRAME_ESR]
	/* A frame record, so that a backtrace goes on in the interrupted code. */
	sub	sp, sp, #16
	stp	x29, x2, [sp]
	mov	x29, sp
	add	x0, sp, #16
	mrs	x3, tpidr_el1
	ldr	x2, [x3, #PERCPU_ON_EMERGENCY_STACK]
	bl	trap_enter

arm64_trap_return:
	add	sp, sp, #16
	msr	daifset, #0xf			/* ELR and SPSR must not be overwritten now */
	ldp	x2, x3, [sp, #FRAME_ELR]
	msr	elr_el1, x2
	msr	spsr_el1, x3
	tst	x3, #0xf
	b.ne	1f
	/* Only a program gets SP_EL0 from the frame: the kernel's names the thread. */
	ldr	x2, [sp, #FRAME_SP]
	msr	sp_el0, x2
1:	ldr	x30, [sp, #FRAME_LR]
	ldp	x2, x3, [sp, #FRAME_X + 16]
	ldp	x4, x5, [sp, #FRAME_X + 32]
	ldp	x6, x7, [sp, #FRAME_X + 48]
	ldp	x8, x9, [sp, #FRAME_X + 64]
	ldp	x10, x11, [sp, #FRAME_X + 80]
	ldp	x12, x13, [sp, #FRAME_X + 96]
	ldp	x14, x15, [sp, #FRAME_X + 112]
	ldp	x16, x17, [sp, #FRAME_X + 128]
	ldp	x18, x19, [sp, #FRAME_X + 144]
	ldp	x20, x21, [sp, #FRAME_X + 160]
	ldp	x22, x23, [sp, #FRAME_X + 176]
	ldp	x24, x25, [sp, #FRAME_X + 192]
	ldp	x26, x27, [sp, #FRAME_X + 208]
	ldp	x28, x29, [sp, #FRAME_X + 224]
	ldp	x0, x1, [sp, #FRAME_X]
	add	sp, sp, #FRAME_SIZE
	eret

/* x0: a program's frame (user.h). Below it is where a trap's frame record would be. */
	.globl	user_return
	.hidden	user_return
user_return:
	sub	sp, x0, #16
	b	arm64_trap_return

/*
 * Both end in a panic, so the program's two thread registers are free to use here. In:
 * sp = the frame's place + x0, x0 = the frame's place.
 */
overflowed:
	msr	tpidrro_el0, x0
	sub	x0, sp, x0
	msr	tpidr_el0, x0
	mov	x0, #TRAP_STACK_OVERFLOW
	b	emergency
misaligned:
	msr	tpidrro_el0, x0
	sub	x0, sp, x0
	msr	tpidr_el0, x0
	mov	x0, #TRAP_STACK_MISALIGNED
emergency:
	msr	contextidr_el1, x0		/* the kind: no program reads this one */
	mrs	x0, tpidr_el1
	ldr	x0, [x0, #PERCPU_ON_EMERGENCY_STACK]
	cbnz	x0, 2f				/* a second one would run over the first's frames */
	mrs	x0, tpidr_el1
	ldr	x0, [x0, #PERCPU_EMERGENCY_STACK_TOP]
	sub	x0, x0, #FRAME_SIZE
	mov	sp, x0
	str	x1, [sp, #FRAME_X + 8]
	mrs	x0, tpidr_el0
	str	x0, [sp, #FRAME_X]
	save_from_x2
	mrs	x0, tpidr_el1
	mov	x1, #1
	str	x1, [x0, #PERCPU_ON_EMERGENCY_STACK]
	mrs	x1, contextidr_el1
	mrs	x2, tpidrro_el0
	add	x2, x2, #FRAME_SIZE
	b	save_state
2:	wfi
	b	2b
	.size	arm64_vectors, . - arm64_vectors
	.section .note.GNU-stack, "", %progbits
