/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * The boot tests' programs (image/UserModeTest.swift). Assembly, because they say what is
 * in every register. The test copies them into a program's page, so they are data here, and
 * jump only relative to where they are.
 */
#include "user.h"

	.arch_extension fp
	.arch_extension simd

	.macro	call number
	mov	x8, #\number
	svc	#0
	.endm

	/* x28: where the kernel sends the program on after the trap that follows. */
	.macro	resume_at label
	adr	x28, \label
	.endm

	.macro	address register
	mov	\register, #(USER_DATA & 0xffff)
	movk	\register, #(USER_DATA >> 16), lsl #16
	.endm

	.section .rodata.user_programs, "a", %progbits
	.globl	user_programs, user_program_registers, user_program_traps, user_program_hostile
	.globl	user_program_spin, user_program_edge, user_program_fork, user_programs_end
	.hidden	user_programs, user_program_registers, user_program_traps, user_program_hostile
	.hidden	user_program_spin, user_program_edge, user_program_fork, user_programs_end
	.balign	4
user_programs:

/*
 * Every register holds its own value, which grows by one each round, so that one which is
 * not saved shows the round before's. The kernel looks at them at each call. x8 has the
 * call, x17 counts, and x9 to x11 have TPIDR_EL0, FPCR and FPSR.
 */
user_program_registers:
	call	USER_CALL_START
	address	x0
	mov	sp, x0
	ldp	q0, q1, [sp, #512]
	ldp	q2, q3, [sp, #544]
	ldp	q4, q5, [sp, #576]
	ldp	q6, q7, [sp, #608]
	ldp	q8, q9, [sp, #640]
	ldp	q10, q11, [sp, #672]
	ldp	q12, q13, [sp, #704]
	ldp	q14, q15, [sp, #736]
	add	x1, sp, #USER_DATA_VECTORS
	ldp	q16, q17, [x1, #256]
	ldp	q18, q19, [x1, #288]
	ldp	q20, q21, [x1, #320]
	ldp	q22, q23, [x1, #352]
	ldp	q24, q25, [x1, #384]
	ldp	q26, q27, [x1, #416]
	ldp	q28, q29, [x1, #448]
	ldp	q30, q31, [x1, #480]
	ldr	x1, [sp, #USER_DATA_CONTROL]
	msr	fpcr, x1
	ldr	x1, [sp, #USER_DATA_CONTROL_2]
	msr	fpsr, x1
	ldr	x1, [sp, #USER_DATA_POINTER]
	msr	tpidr_el0, x1
1:	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7, 12, 13, 14, 15, 16, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30
	ldr	x17, [sp, #(\n * 8)]
	add	x17, x17, #1
	str	x17, [sp, #(\n * 8)]
	.endr
	ldp	x0, x1, [sp, #0]
	ldp	x2, x3, [sp, #16]
	ldp	x4, x5, [sp, #32]
	ldp	x6, x7, [sp, #48]
	ldp	x12, x13, [sp, #96]
	ldp	x14, x15, [sp, #112]
	ldr	x16, [sp, #128]
	ldp	x18, x19, [sp, #144]
	ldp	x20, x21, [sp, #160]
	ldp	x22, x23, [sp, #176]
	ldp	x24, x25, [sp, #192]
	ldp	x26, x27, [sp, #208]
	ldp	x28, x29, [sp, #224]
	ldr	x30, [sp, #240]
	ldr	x17, [sp, #USER_DATA_SPIN]
2:	subs	x17, x17, #1		/* leaves Z and C set */
	b.ne	2b
	add	x17, sp, #USER_DATA_SEEN
	stp	q0, q1, [x17, #0]
	stp	q2, q3, [x17, #32]
	stp	q4, q5, [x17, #64]
	stp	q6, q7, [x17, #96]
	stp	q8, q9, [x17, #128]
	stp	q10, q11, [x17, #160]
	stp	q12, q13, [x17, #192]
	stp	q14, q15, [x17, #224]
	stp	q16, q17, [x17, #256]
	stp	q18, q19, [x17, #288]
	stp	q20, q21, [x17, #320]
	stp	q22, q23, [x17, #352]
	stp	q24, q25, [x17, #384]
	stp	q26, q27, [x17, #416]
	stp	q28, q29, [x17, #448]
	stp	q30, q31, [x17, #480]
	mov	x17, #0
	mrs	x9, tpidr_el0
	mrs	x10, fpcr
	mrs	x11, fpsr
	call	USER_CALL_CHECK
	call	USER_CALL_CHECK_FULL
	call	USER_CALL_CHECK_AGAIN
	b	1b

/* x0: a kernel address. Traps of each kind, and a system call that nobody has. */
user_program_traps:
	mov	x27, x0
	call	USER_CALL_UNKNOWN
	/* The error and the carry flag come back as the handler set them. */
	cset	x1, cs
	call	USER_CALL_REPORT
	resume_at 1f
	udf	#0
1:	resume_at 1f
	brk	#0
1:	resume_at 1f
	ldr	x0, [x27]
1:	resume_at 1f
	msr	daifset, #2
1:	resume_at 1f
	adr	x0, user_programs
	strb	wzr, [x0]
1:	resume_at 1f
	address	x0
	br	x0
1:	resume_at 1f
	mrs	x0, sctlr_el1
1:	call	USER_CALL_DONE

/*
 * State that a program may set, and that must not harm the kernel: a stack pointer that is
 * none, and a program counter that no code can be at.
 */
user_program_hostile:
	mov	x1, #0x8000000000000000
	mov	sp, x1
	call	USER_CALL_CLOSED
	resume_at 1f
	brk	#0
1:	address	x1
	add	x1, x1, #USER_DATA_STACK
	mov	sp, x1
	/* The flags, and interrupts while they are set. */
	mov	x1, #0xf0000000
	msr	nzcv, x1
	address	x1
	ldr	x2, [x1, #USER_DATA_SPIN]
2:	sub	x2, x2, #1
	cbnz	x2, 2b
	call	USER_CALL_CLOSED
	resume_at 1f
	call	USER_CALL_UNREACHABLE
	udf	#0
	/* A program counter that is not aligned. */
1:	resume_at 1f
	adr	x0, user_programs + 2
	br	x0
1:	call	USER_CALL_REFUSED
	call	USER_CALL_DONE

/*
 * `fork` and `vfork` as a program sees them: the result, the registers, and whose memory a
 * write is to.
 */
user_program_fork:
	mov	x19, #0x5eed
	fmov	d8, x19
	call	USER_CALL_FORK
	mov	x20, x0
	mov	x2, x19
	fmov	x3, d8
	call	USER_CALL_FORKED
	address	x4
	cbnz	x20, 1f
	mov	x5, #0x77
	str	x5, [x4, #USER_DATA_COUNT]
	call	USER_CALL_DONE
1:	ldr	x0, [x4, #USER_DATA_COUNT]
	call	USER_CALL_UNCHANGED
	call	USER_CALL_VFORK
	address	x4
	cbnz	x0, 2f
	mov	x5, #0x88
	str	x5, [x4, #USER_DATA_COUNT]
	call	USER_CALL_DONE
2:	ldr	x0, [x4, #USER_DATA_COUNT]
	call	USER_CALL_SHARED
	call	USER_CALL_DONE

/* Computes, and makes no call until it is told to end. */
user_program_spin:
	address	x1
1:	ldr	x2, [x1, #USER_DATA_COUNT]
	add	x2, x2, #1
	str	x2, [x1, #USER_DATA_COUNT]
	ldr	x2, [x1, #USER_DATA_STOP]
	cbz	x2, 1b
	call	USER_CALL_DONE

user_program_edge:
	svc	#0
user_programs_end:
	.section .note.GNU-stack, "", %progbits
