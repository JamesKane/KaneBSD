/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because the tests of traps and switches (image/ArchTest+RISCV64.swift) put a
 * known value into every register, and run code that no compiler writes. The linker drops
 * all of it from a kernel that does not test.
 */
#include "riscv64.h"

#define	PATTERN		0x5a5a000000000000
#define	USER_PATTERN	0x7500000000000000

/*
 * void riscv_test_trap(uint64_t which, uint64_t target, uint64_t results[32]);
 *
 * Loads x1 to x31 with PATTERN + the register's number, except sp, tp, and t0, which has
 * `target`. Then runs the instruction of case `which`, which traps. Afterwards results[i]
 * has xi, results[0] has sp from before, and results[2] sp from after.
 *
 * The stack: results at 0, the caller's ra, s0 to s11 and gp at 256, then `results`.
 */
#define	TEST_FRAME	384
#define	SAVED		256
#define	RESULTS		368

.macro	fill
	.irp	n, 1, 3, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31
	li	x\n, PATTERN + \n
	.endr
.endm

.macro	trap_case number, instructions:vararg
case_\number:
	fill
	\instructions
	j	stored
.endm

	.section .text.riscv_test_trap, "ax", @progbits
	.balign	4
	.globl	riscv_test_trap
	.hidden	riscv_test_trap
	.type	riscv_test_trap, @function
riscv_test_trap:
	addi	sp, sp, -TEST_FRAME
	sd	ra, (SAVED + 0 * 8)(sp)
	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11
	sd	s\n, (SAVED + (\n + 1) * 8)(sp)
	.endr
	sd	gp, (SAVED + 13 * 8)(sp)
	sd	a2, RESULTS(sp)
	sd	sp, 0(sp)
	mv	t0, a1
	.irp	n, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12
	li	t1, \n
	beq	a0, t1, case_\n
	.endr
	unimp

	.option	push
	.option	norvc
	trap_case 1, ebreak
	trap_case 3, unimp
	/* The FPU is off, so even reading its flags is illegal. */
	trap_case 5, csrr zero, fflags
	trap_case 6, lr.w zero, (t0)
	trap_case 7, sc.w zero, zero, (t0)
	trap_case 8, ld zero, 0(t0)
	trap_case 9, sd zero, 0(t0)
	trap_case 10, jalr ra, 0(t0)
	.option	pop

	.option	push
	.option	rvc
	trap_case 2, c.ebreak
	trap_case 4, c.unimp
	.option	pop

	/* A stack pointer that is not aligned. */
case_11:
	fill
	addi	sp, sp, -3
	ebreak
	addi	sp, sp, 3
	j	stored

	/* A software interrupt that the caller made pending arrives once SIE is set. */
case_12:
	fill
	csrsi	sstatus, RISCV_SSTATUS_SIE
	nop
	csrci	sstatus, RISCV_SSTATUS_SIE

stored:
	.irp	n, 1, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31
	sd	x\n, (\n * 8)(sp)
	.endr
	sd	sp, (2 * 8)(sp)
	ld	t0, RESULTS(sp)
	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31
	ld	t1, (\n * 8)(sp)
	sd	t1, (\n * 8)(t0)
	.endr
	ld	ra, (SAVED + 0 * 8)(sp)
	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11
	ld	s\n, (SAVED + (\n + 1) * 8)(sp)
	.endr
	ld	gp, (SAVED + 13 * 8)(sp)
	addi	sp, sp, TEST_FRAME
	ret
	.size	riscv_test_trap, . - riscv_test_trap

/*
 * uint64_t riscv_test_fixup(uint64_t address);
 * The word at `address`, or ~0 when reading it faults: the copy of a program's memory in
 * the small (.fixups).
 */
	.section .text.riscv_test_fixup, "ax", @progbits
	.balign	4
	.globl	riscv_test_fixup
	.hidden	riscv_test_fixup
	.type	riscv_test_fixup, @function
riscv_test_fixup:
1:	ld	a0, 0(a0)
	ret
2:	li	a0, -1
	ret
	.size	riscv_test_fixup, . - riscv_test_fixup
	.section .fixups, "a", @progbits
	.balign	8
	.quad	1b, 2b

/*
 * uint64_t riscv_test_switch(uint64_t *save_sp, uint64_t new_sp, void *previous,
 *     uint64_t base, void **returned);
 * Switches with base + n in each sn. When switched back to, stores what context_switch
 * returned, and counts the sn that have changed.
 */
	.section .text.riscv_test_switch, "ax", @progbits
	.balign	4
	.globl	riscv_test_switch
	.hidden	riscv_test_switch
	.type	riscv_test_switch, @function
riscv_test_switch:
	addi	sp, sp, -128
	sd	ra, 0(sp)
	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11
	sd	s\n, (8 + \n * 8)(sp)
	addi	s\n, a3, \n
	.endr
	sd	a3, 104(sp)
	sd	a4, 112(sp)
	call	context_switch
	ld	t0, 112(sp)
	sd	a0, 0(t0)
	ld	t0, 104(sp)
	li	a0, 0
	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11
	addi	t1, t0, \n
	xor	t1, t1, s\n
	snez	t1, t1
	add	a0, a0, t1
	ld	s\n, (8 + \n * 8)(sp)
	.endr
	ld	ra, 0(sp)
	addi	sp, sp, 128
	ret
	.size	riscv_test_switch, . - riscv_test_switch

/*
 * void riscv_test_enter_user(uint64_t pc, uint64_t user_sp);
 * Runs a program at `pc`, with USER_PATTERN + n in each xn but sp. The trap handler brings
 * it back: it sends the frame to riscv_test_user_back, in the kernel, on the stack that is
 * in riscv_test_user_return.
 */
	.section .text.riscv_test_enter_user, "ax", @progbits
	.balign	4
	.globl	riscv_test_enter_user, riscv_test_user_back
	.hidden	riscv_test_enter_user, riscv_test_user_back
	.type	riscv_test_enter_user, @function
riscv_test_enter_user:
	addi	sp, sp, -128
	sd	ra, 0(sp)
	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11
	sd	s\n, (8 + \n * 8)(sp)
	.endr
	sd	gp, 104(sp)
	lla	t0, riscv_test_user_return
	sd	sp, 0(t0)
	csrw	sepc, a0
	li	t0, RISCV_SSTATUS_SPP | RISCV_SSTATUS_SPIE
	csrc	sstatus, t0
	csrw	sscratch, tp
	mv	sp, a1
	.irp	n, 1, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31
	li	x\n, USER_PATTERN + \n
	.endr
	sret
riscv_test_user_back:
	ld	ra, 0(sp)
	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11
	ld	s\n, (8 + \n * 8)(sp)
	.endr
	ld	gp, 104(sp)
	addi	sp, sp, 128
	ret
	.size	riscv_test_enter_user, . - riscv_test_enter_user

	/* The program. A page of its own, which is all that is mapped for it. */
	.section .text.riscv_test_program, "ax", @progbits
	.balign	4096
	.globl	riscv_test_program
	.hidden	riscv_test_program
riscv_test_program:
	.option	push
	.option	norvc
	ecall			/* every register is checked */
	ecall			/* and once more, after a return to the program */
	ld	zero, 0(t0)	/* t0 was given a kernel address */
	ecall			/* back to the kernel */
	unimp
	.option	pop
	.balign	4096

	.section .bss.riscv_test_user_return, "aw", @nobits
	.balign	8
	.globl	riscv_test_user_return
	.hidden	riscv_test_user_return
riscv_test_user_return:
	.skip	8

	/*
	 * Memory for stacks and page tables. Ten slots, so that the first five are stacks like
	 * every other, and the rest pages.
	 */
	.section .bss.riscv_test_memory, "aw", @nobits
	.balign	32768
	.globl	riscv_test_memory
	.hidden	riscv_test_memory
riscv_test_memory:
	.skip	10 * 32768
	.section .note.GNU-stack, "", @progbits
