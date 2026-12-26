/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * The boot tests' programs (image/UserModeTest.swift). Assembly, because they say what is
 * in every register. The test copies them into a program's page, so they are data here, and
 * jump only relative to where they are.
 */
#include "user.h"

	.macro	call number
	li	t0, \number
	ecall
	.endm

	/* s11: where the kernel sends the program on after the trap that follows. */
	.macro	resume_at label
	lla	s11, \label
	.endm

	.section .rodata.user_programs, "a", @progbits
	.option	push
	.option	arch, +f, +d
	.option	norelax
	.globl	user_programs, user_program_registers, user_program_traps, user_program_hostile
	.globl	user_program_spin, user_program_edge, user_program_fork, user_programs_end
	.hidden	user_programs, user_program_registers, user_program_traps, user_program_hostile
	.hidden	user_program_spin, user_program_edge, user_program_fork, user_programs_end
	.balign	4
user_programs:

/*
 * Every register holds its own value, which grows by one each round, so that one which is
 * not saved shows the round before's. The kernel looks at them at each call. The values
 * are by the register's number. t0 has the call, t6 counts and t4 has fcsr. gp and tp are
 * the program's too.
 */
user_program_registers:
	call	USER_CALL_START
	li	sp, USER_DATA
	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31
	fld	f\n, (USER_DATA_VECTORS + \n * 8)(sp)
	.endr
	ld	t1, USER_DATA_CONTROL(sp)
	fscsr	t1
1:	.irp	n, 1, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 30
	ld	t6, (\n * 8)(sp)
	addi	t6, t6, 1
	sd	t6, (\n * 8)(sp)
	ld	x\n, (\n * 8)(sp)
	.endr
	ld	t6, USER_DATA_SPIN(sp)
2:	addi	t6, t6, -1
	bnez	t6, 2b
	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31
	fsd	f\n, (USER_DATA_SEEN + \n * 8)(sp)
	.endr
	frcsr	t4
	call	USER_CALL_CHECK
	call	USER_CALL_CHECK_FULL
	call	USER_CALL_CHECK_AGAIN
	j	1b

/* a0: a kernel address. Traps of each kind, and a system call that nobody has. */
user_program_traps:
	mv	s10, a0
	call	USER_CALL_UNKNOWN
	/* The error and t0 come back as the handler set them. */
	mv	a1, t0
	call	USER_CALL_REPORT
	resume_at 1f
	.word	0
1:	resume_at 1f
	ebreak
1:	resume_at 1f
	ld	a0, 0(s10)
1:	resume_at 1f
	lla	a0, user_programs
	sb	zero, 0(a0)
1:	resume_at 1f
	li	a0, USER_DATA
	jr	a0
1:	resume_at 1f
	/* Privileged. OpenSBI, which sees it first, says so on the console. */
	sfence.vma
1:	call	USER_CALL_DONE

/*
 * State that a program may set, and that must not harm the kernel: a stack pointer that is
 * none, the registers that the kernel uses for itself, and a program counter that no code
 * can be at.
 */
user_program_hostile:
	li	sp, -8
	li	tp, -8
	li	gp, -8
	call	USER_CALL_CLOSED
	resume_at 1f
	ebreak
1:	li	t1, USER_DATA
	ld	t2, USER_DATA_SPIN(t1)
2:	addi	t2, t2, -1
	bnez	t2, 2b
	call	USER_CALL_CLOSED
	resume_at 1f
	call	USER_CALL_UNREACHABLE
	.word	0
	/* An address that no table has, between the halves. */
1:	resume_at 1f
	li	a0, 1
	slli	a0, a0, 62
	jr	a0
1:	call	USER_CALL_REFUSED
	call	USER_CALL_DONE

/*
 * `fork` and `vfork` as a program sees them: the result, the registers, and whose memory a
 * write is to.
 */
user_program_fork:
	li	s2, 0x5eed
	fmv.d.x	fs2, s2
	call	USER_CALL_FORK
	mv	s3, a0
	mv	a2, s2
	fmv.x.d	a3, fs2
	call	USER_CALL_FORKED
	li	t1, USER_DATA
	bnez	s3, 1f
	li	t2, 0x77
	sd	t2, USER_DATA_COUNT(t1)
	call	USER_CALL_DONE
1:	ld	a0, USER_DATA_COUNT(t1)
	call	USER_CALL_UNCHANGED
	call	USER_CALL_VFORK
	li	t1, USER_DATA
	bnez	a0, 2f
	li	t2, 0x88
	sd	t2, USER_DATA_COUNT(t1)
	call	USER_CALL_DONE
2:	ld	a0, USER_DATA_COUNT(t1)
	call	USER_CALL_SHARED
	call	USER_CALL_DONE

/* Computes, and makes no call until it is told to end. */
user_program_spin:
	li	t1, USER_DATA
1:	ld	t2, USER_DATA_COUNT(t1)
	addi	t2, t2, 1
	sd	t2, USER_DATA_COUNT(t1)
	ld	t2, USER_DATA_STOP(t1)
	beqz	t2, 1b
	call	USER_CALL_DONE

user_program_edge:
	ecall
user_programs_end:
	.option	pop
	.section .note.GNU-stack, "", @progbits
