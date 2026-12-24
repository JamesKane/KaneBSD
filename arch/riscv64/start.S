/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because a hart arrives with translation off and no stack, and because the
 * tables change under the code that runs. docs/lld/kernel-layout.md, "Starting a CPU" and
 * "From the loader to Swift".
 */
#include "riscv64.h"
#include "start.h"

	.section .text.table_switch, "ax", @progbits
	.balign	4
	.globl	table_switch
	.hidden	table_switch
	.type	table_switch, @function
table_switch:
	srli	a0, a0, 12
	li	t0, RISCV_SATP_SV39
	or	a0, a0, t0
	/* The new table's entries, written before, are seen by the walks after satp. */
	sfence.vma
	csrw	satp, a0
	sfence.vma			/* everything of the old table, global too */
	ret
	.size	table_switch, . - table_switch

	/*
	 * The start page: what SBI's hart_start is given, and alone on its page. A start table
	 * maps it one to one. a0 is the hart id. Everything here is at its physical address.
	 */
	.section .text.start_page, "ax", @progbits
	.balign	4096
	.globl	secondary_start, riscv_start_satp
	.hidden	secondary_start, riscv_start_satp
	.type	secondary_start, @function
secondary_start:
	csrci	sstatus, RISCV_SSTATUS_SIE
	csrw	sie, zero
	/* The image was written by another hart. QEMU does not check this. */
	fence.i
	ld	t0, riscv_start_satp
	ld	t1, .Lstart_linked
	csrw	stvec, t1		/* if the next fetch faults, it arrives there too */
	/* Nothing older than the tables is used, before or after satp. QEMU does not check. */
	sfence.vma
	csrw	satp, t0
	sfence.vma
	jr	t1
	.balign	8
riscv_start_satp:
	.quad	0
.Lstart_linked:
	.quad	secondary_linked
	.size	secondary_start, . - secondary_start
	.balign	4096

	.section .text.secondary_linked, "ax", @progbits
	.balign	4
	.type	secondary_linked, @function
secondary_linked:
	lla	t0, secondary_halt
	csrw	stvec, t0		/* until it has a stack and an area */
	csrw	sscratch, zero
	li	t0, RISCV_SSTATUS_FS_VS | RISCV_SSTATUS_SUM
	csrc	sstatus, t0
	/* The claim: our id becomes ARRIVED, or the block is not for us. */
	lla	t0, riscv_start_block
	li	t1, START_ARRIVED
1:	lr.d.aqrl	t2, (t0)	/* what follows sees what was written before the id */
	bne	t2, a0, secondary_halt
	sc.d.rl	t2, t1, (t0)
	bnez	t2, 1b
	ld	sp, START_STACK_TOP(t0)
	addi	sp, sp, -16		/* the top words are kept for the switch */
	ld	tp, START_AREA(t0)
	lla	t0, trap_vector
	csrw	stvec, t0
	mv	a0, tp
	mv	fp, zero
	mv	ra, zero
	call	secondary_main
	.balign	4
secondary_halt:
	wfi
	j	secondary_halt
	.size	secondary_linked, . - secondary_linked

	.section .data.riscv_start_block, "aw", @progbits
	.balign	8
	.globl	riscv_start_block
	.hidden	riscv_start_block
	.type	riscv_start_block, @object
riscv_start_block:
	.quad	START_NONE
	.quad	0
	.quad	0
	.size	riscv_start_block, . - riscv_start_block
	.section .note.GNU-stack, "", @progbits
