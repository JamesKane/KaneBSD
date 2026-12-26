/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * The boot tests' programs (image/UserModeTest.swift). Assembly, because they say what is
 * in every register. The test copies them into a program's page, so they are data here, and
 * jump only relative to where they are.
 */
#include "user.h"

#define	D(offset)	USER_DATA + offset
#define	VALUE(n)	USER_DATA + 8 * n

	.macro	call number
	movq	$\number, %rax
	syscall
	.endm

	/* %r15: where the kernel sends the program on after the trap that follows. */
	.macro	resume_at label
	leaq	\label(%rip), %r15
	.endm

	.section .rodata.user_programs, "a", @progbits
	.globl	user_programs, user_program_registers, user_program_traps, user_program_hostile
	.globl	user_program_spin, user_program_edge, user_program_fork, user_programs_end
	.hidden	user_programs, user_program_registers, user_program_traps, user_program_hostile
	.hidden	user_program_spin, user_program_edge, user_program_fork, user_programs_end
user_programs:

/*
 * Every register holds its own value, which grows by one each round, so that one which is
 * not saved shows the round before's. The kernel looks at them at each call. The values are
 * by the frame's order: %rdi, %rsi, %rdx, %rcx, %r8, %r9, %rax, %rbx, %rbp, %r10 to
 * %r15.
 */
user_program_registers:
	call	USER_CALL_START
	cmpq	$0, D(USER_DATA_HAS_AVX)
	je	1f
	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15
	vmovdqu	D(USER_DATA_VECTORS) + 32 * \n, %ymm\n
	.endr
	jmp	2f
1:	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15
	movdqu	D(USER_DATA_VECTORS) + 32 * \n, %xmm\n
	.endr
2:	ldmxcsr	D(USER_DATA_CONTROL)
	fldcw	D(USER_DATA_CONTROL_2)
	fildq	D(USER_DATA_X87)
	movq	$USER_DATA, %rsp
	/* CF and DF stay set: `dec` leaves CF, and the kernel must clear DF for itself. */
	std
	stc

	.macro	held
	movq	VALUE(4), %r8
	movq	VALUE(5), %r9
	movq	VALUE(9), %r10
	movq	VALUE(10), %r11
	movq	D(USER_DATA_SPIN), %rcx
4:	decq	%rcx
	jnz	4b
	movq	%r11, D(USER_DATA_MORE) + 16
	.endm

3:	.irp	n, 0, 1, 2, 4, 5, 7, 8, 9, 10, 11, 12
	incq	VALUE(\n)
	.endr
	movq	VALUE(0), %rdi
	movq	VALUE(1), %rsi
	movq	VALUE(2), %rdx
	movq	VALUE(7), %rbx
	movq	VALUE(8), %rbp
	movq	VALUE(11), %r12
	movq	VALUE(12), %r13
	/* Each round again, through the bases that a switch carries. */
	movq	%gs:0, %r14
	movq	%fs:0, %r15
	held
	cmpq	$0, D(USER_DATA_HAS_AVX)
	je	1f
	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15
	vmovdqu	%ymm\n, D(USER_DATA_SEEN) + 32 * \n
	.endr
	jmp	2f
1:	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15
	movdqu	%xmm\n, D(USER_DATA_SEEN) + 32 * \n
	.endr
	/* `cmpq` and `jmp` above changed the flags that the calls are to find. */
2:	movq	$1, %rcx
	stc
	decq	%rcx
	stmxcsr	D(USER_DATA_MORE)
	fnstcw	D(USER_DATA_MORE) + 4
	fistpll	D(USER_DATA_MORE) + 8
	fildq	D(USER_DATA_MORE) + 8
	call	USER_CALL_CHECK
	held
	call	USER_CALL_CHECK_FULL
	call	USER_CALL_CHECK_AGAIN
	incq	D(USER_DATA_COUNT)
	/* `incq` changed the flags. */
	movq	$1, %rcx
	stc
	decq	%rcx
	jmp	3b

/*
 * %rdi: a kernel address. Traps of each kind, which the kernel sends on to %r15, and a
 * system call that nobody has.
 */
user_program_traps:
	movq	%rdi, %r14
	call	USER_CALL_UNKNOWN
	/* The error and the carry flag come back as the handler set them. */
	setc	%sil
	movzbl	%sil, %esi
	movq	%rax, %rdi
	call	USER_CALL_REPORT
	resume_at 1f
	ud2
1:	resume_at 1f
	int3
1:	resume_at 1f
	movq	(%r14), %rax
1:	resume_at 1f
	cli
1:	resume_at 1f
	movb	$0, user_programs(%rip)
1:	resume_at 1f
	movq	$USER_DATA, %rax
	jmpq	*%rax
1:	resume_at 1f
	int	$0x80
1:	resume_at 1f
	xorl	%edx, %edx
	xorl	%ecx, %ecx
	divl	%ecx
1:	call	USER_CALL_DONE

/*
 * State that a program may set, and that must not harm the kernel: AC, which opens its pages
 * to the kernel, DF, NT, TF, a stack pointer that is none, and a %rip to return to that is
 * not canonical.
 */
user_program_hostile:
	movq	$D(USER_DATA_STACK), %rsp
	pushfq
	orq	$0x44400, (%rsp)	/* AC, NT, DF */
	popfq
	resume_at 1f
	int3
1:	resume_at 1f
	ud2
1:	call	USER_CALL_CLOSED
	/* Interrupts come while these flags are set. */
	movq	D(USER_DATA_SPIN), %rcx
2:	decq	%rcx
	jnz	2b
	call	USER_CALL_CLOSED
	/* A stack pointer that is not canonical, at a call and at a trap. */
	movabsq	$0x8000000000000000, %rsp
	call	USER_CALL_CLOSED
	resume_at 1f
	int3
1:	movq	$D(USER_DATA_STACK), %rsp
	/* TF: a single step after the next instruction, which the kernel clears. */
	pushfq
	orq	$0x100, (%rsp)
	popfq
	nop
	/* And with TF at a `syscall`. */
	movq	$USER_CALL_CLOSED, %rax
	pushfq
	orq	$0x100, (%rsp)
	popfq
	syscall
	nop
	resume_at 1f
	call	USER_CALL_UNREACHABLE
	ud2
1:	resume_at 1f
	movq	$USER_CALL_EDGE, %rax
	movabsq	$0x7ffffffffffe, %rcx
	jmpq	*%rcx
1:	call	USER_CALL_REFUSED
	call	USER_CALL_DONE

/*
 * `fork` and `vfork` as a program sees them: the result, the registers, and whose memory a
 * write is to.
 */
user_program_fork:
	movq	$0x5eed, %r12
	movq	%r12, %xmm7
	call	USER_CALL_FORK
	movq	%rax, %r13
	movq	%rax, %rdi
	movq	%rdx, %rsi
	movq	%r12, %rdx
	movq	%xmm7, %r10
	call	USER_CALL_FORKED
	testq	%r13, %r13
	jnz	1f
	movq	$0x77, D(USER_DATA_COUNT)
	call	USER_CALL_DONE
1:	movq	D(USER_DATA_COUNT), %rdi
	call	USER_CALL_UNCHANGED
	call	USER_CALL_VFORK
	testq	%rax, %rax
	jnz	2f
	movq	$0x88, D(USER_DATA_COUNT)
	call	USER_CALL_DONE
2:	movq	D(USER_DATA_COUNT), %rdi
	call	USER_CALL_SHARED
	call	USER_CALL_DONE

/* Computes, and makes no call until it is told to end. */
user_program_spin:
1:	incq	D(USER_DATA_COUNT)
	cmpq	$0, D(USER_DATA_STOP)
	je	1b
	call	USER_CALL_DONE

/*
 * For the last two bytes of the user half: the address after this `syscall` is not
 * canonical, and `sysretq` to it would fault in the kernel, with the program's %rsp.
 */
user_program_edge:
	syscall
user_programs_end:
	.section .note.GNU-stack, "", @progbits
