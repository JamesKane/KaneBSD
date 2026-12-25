/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because a trap arrives with no free register and perhaps no usable stack.
 * docs/lld/kernel-layout.md, "Traps".
 *
 * In the kernel tp is this CPU's area and sscratch is 0. While a program runs, sscratch is
 * the area and tp is the program's. So the first exchange of the two tells where a trap
 * came from, and yields the area either way.
 *
 * A trap inside this code is a bug. trap_enter sees that by its address and panics. For it
 * to get there, the nested entry must find the area:
 *
 *   sscratch == 0		the ordinary case of a trap from the kernel
 *   sscratch == the area	the exchange gives tp the area
 *
 * The second is what the kernel's entry has until it clears sscratch, and the exit to a
 * program after it sets it. Only the entry from a program has a few instructions where
 * sscratch is the program's tp; they write nothing but the area.
 */
#include "percpu.h"
#include "riscv64.h"
#include "trapframe.h"

/* Above the frame: a frame record, so that a backtrace goes on into what was interrupted. */
#define	RECORD		FRAME_SIZE
#define	TRAP_SIZE	(FRAME_SIZE + 16)
/* A word of the frame that nothing uses: the frame's fields end at 280. */
#define	FRAME_SPARE	(FRAME_SIZE - 8)

/* sp is the frame. t0, sp and tp of the interrupted code are in the area. */
.macro save_registers
	sd	ra, FRAME_RA(sp)
	sd	gp, FRAME_GP(sp)
	ld	t0, PERCPU_SCRATCH(tp)
	sd	t0, (FRAME_T + 0 * 8)(sp)
	ld	t0, (PERCPU_SCRATCH + 8)(tp)
	sd	t0, FRAME_SP(sp)
	ld	t0, PERCPU_PORT(tp)
	sd	t0, FRAME_TP(sp)
	sd	t1, (FRAME_T + 1 * 8)(sp)
	sd	t2, (FRAME_T + 2 * 8)(sp)
	sd	t3, (FRAME_T + 3 * 8)(sp)
	sd	t4, (FRAME_T + 4 * 8)(sp)
	sd	t5, (FRAME_T + 5 * 8)(sp)
	sd	t6, (FRAME_T + 6 * 8)(sp)
	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11
	sd	s\n, (FRAME_S + \n * 8)(sp)
	.endr
	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7
	sd	a\n, (FRAME_A + \n * 8)(sp)
	.endr
	csrr	t0, sepc
	sd	t0, FRAME_SEPC(sp)
	csrr	t0, sstatus
	sd	t0, FRAME_SSTATUS(sp)
	csrr	t0, stval
	sd	t0, FRAME_STVAL(sp)
	csrr	t0, scause
	sd	t0, FRAME_SCAUSE(sp)
	/*
	 * A trap inside a copy from a program must not leave its pages open. And the kernel
	 * has no floating point, which a program's status allows. The frame keeps both.
	 */
	li	t0, RISCV_SSTATUS_SUM | RISCV_SSTATUS_FS_VS
	csrc	sstatus, t0
.endm

/* The registers that the exit restores while it still needs sp, t0 and tp. */
.macro restore_registers
	ld	ra, FRAME_RA(sp)
	ld	gp, FRAME_GP(sp)
	ld	t1, (FRAME_T + 1 * 8)(sp)
	ld	t2, (FRAME_T + 2 * 8)(sp)
	ld	t3, (FRAME_T + 3 * 8)(sp)
	ld	t4, (FRAME_T + 4 * 8)(sp)
	ld	t5, (FRAME_T + 5 * 8)(sp)
	ld	t6, (FRAME_T + 6 * 8)(sp)
	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11
	ld	s\n, (FRAME_S + \n * 8)(sp)
	.endr
	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7
	ld	a\n, (FRAME_A + \n * 8)(sp)
	.endr
.endm

	.section .text.trap, "ax", @progbits
	.balign	4
	.globl	riscv_trap_code_start, riscv_trap_code_end, trap_vector
	.hidden	riscv_trap_code_start, riscv_trap_code_end, trap_vector
riscv_trap_code_start:
	.type	trap_vector, @function
trap_vector:
	csrrw	tp, sscratch, tp
	bnez	tp, 1f
	csrr	tp, sscratch		/* from the kernel: tp was the area */
1:	sd	t0, PERCPU_SCRATCH(tp)
	csrrw	t0, sscratch, zero	/* from here a nested trap counts as the kernel's */
	sd	t0, PERCPU_PORT(tp)	/* riscv64 has no other use for this word */
	sd	sp, (PERCPU_SCRATCH + 8)(tp)
	csrr	t0, sstatus
	andi	t0, t0, RISCV_SSTATUS_SPP
	beqz	t0, from_program

	/*
	 * Bit 14 is set in every address of a stack and clear in its guard. Tested on the
	 * frame's lowest address, before anything is stored there.
	 */
	addi	sp, sp, -TRAP_SIZE
	andi	sp, sp, -16
	srli	t0, sp, 14
	andi	t0, t0, 1
	beqz	t0, overflow

	save_registers
kernel_frame:
	sd	s0, RECORD(sp)
	ld	t0, FRAME_SEPC(sp)
	sd	t0, (RECORD + 8)(sp)
	addi	s0, sp, TRAP_SIZE
	li	a1, 0
enter:
	mv	a0, sp
	call	trap_enter

	/* sp is the frame again. Interrupts are still masked. */
trap_return:
	/*
	 * Ends a reservation of the interrupted code: the handler may have written the word
	 * that it loaded, and the hart need not notice its own stores. QEMU does not check
	 * this.
	 */
	addi	t0, sp, FRAME_SPARE
	sc.d	zero, zero, (t0)
	ld	t0, FRAME_SEPC(sp)
	csrw	sepc, t0
	ld	t0, FRAME_SSTATUS(sp)
	andi	t1, t0, RISCV_SSTATUS_SPP
	andi	t0, t0, ~RISCV_SSTATUS_SIE
	bnez	t1, 1f

	/* To a program, which always runs with interrupts on. */
	ori	t0, t0, RISCV_SSTATUS_SPIE
	csrw	sstatus, t0
	restore_registers
	csrw	sscratch, tp		/* a nested trap still finds the area */
	ld	tp, FRAME_TP(sp)
	ld	t0, (FRAME_T + 0 * 8)(sp)
	ld	sp, FRAME_SP(sp)
	sret

	/* To the kernel. tp stays: the thread may be on another hart than the frame's. */
1:	csrw	sstatus, t0
	restore_registers
	ld	t0, (FRAME_T + 0 * 8)(sp)
	ld	sp, FRAME_SP(sp)
	sret

from_program:
	/* Already below the word where context_switch keeps the stack pointer. */
	ld	sp, PERCPU_KERNEL_STACK_TOP(tp)
	addi	sp, sp, -TRAP_SIZE
	andi	sp, sp, -16
	save_registers
	sd	zero, RECORD(sp)	/* a backtrace ends here */
	sd	zero, (RECORD + 8)(sp)
	addi	s0, sp, TRAP_SIZE
	li	a1, 0
	j	enter

overflow:
	/* A second one must not start again at the top, over live frames. */
	ld	t0, PERCPU_ON_EMERGENCY_STACK(tp)
	bnez	t0, halt
	li	t0, 1
	sd	t0, PERCPU_ON_EMERGENCY_STACK(tp)
	ld	sp, PERCPU_EMERGENCY_STACK_TOP(tp)
	addi	sp, sp, -TRAP_SIZE
	save_registers
	sd	s0, RECORD(sp)
	ld	t0, FRAME_SEPC(sp)
	sd	t0, (RECORD + 8)(sp)
	addi	s0, sp, TRAP_SIZE
	li	a1, 1
	j	enter

halt:	wfi
	j	halt

/* a0: a program's frame (user.h). */
	.globl	user_return
	.hidden	user_return
user_return:
	mv	sp, a0
	j	trap_return
riscv_trap_code_end:
	.size	trap_vector, . - trap_vector
	.section .note.GNU-stack, "", @progbits
