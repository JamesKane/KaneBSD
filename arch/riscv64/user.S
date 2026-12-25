/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because the copy routines must be their own code, with a fixup at each
 * instruction that touches a program's memory, and because the registers that the kernel
 * does not use have no name in Swift (arch/include/user.h).
 */
#include "riscv64.h"

/* The area: f0 to f31, then fcsr. */
#define	AREA_FCSR	256
/* sstatus.FS: on for these two routines alone. */
#define	FS_DIRTY	0x6000

	.section .text.user_registers, "ax", @progbits
	.option	push
	.option	arch, +f, +d
	.balign	4
	.globl	user_registers_save
	.hidden	user_registers_save
	.type	user_registers_save, @function
user_registers_save:
	li	t0, FS_DIRTY
	csrs	sstatus, t0
	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31
	fsd	f\n, (\n * 8)(a0)
	.endr
	frcsr	t1
	sd	t1, AREA_FCSR(a0)
	csrc	sstatus, t0
	ret
	.size	user_registers_save, . - user_registers_save

	.globl	user_registers_restore
	.hidden	user_registers_restore
	.type	user_registers_restore, @function
user_registers_restore:
	li	t0, FS_DIRTY
	csrs	sstatus, t0
	.irp	n, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31
	fld	f\n, (\n * 8)(a0)
	.endr
	ld	t1, AREA_FCSR(a0)
	fscsr	t1
	csrc	sstatus, t0
	ret
	.size	user_registers_restore, . - user_registers_restore
	.option	pop

/* sstatus.SUM. Changes t0. */
	.macro	open_access
	li	t0, RISCV_SSTATUS_SUM
	csrs	sstatus, t0
	.endm
	.macro	close_access
	li	t0, RISCV_SSTATUS_SUM
	csrc	sstatus, t0
	.endm

/* A fault of the instruction at `from` goes on at `to`. */
	.macro	fixup from, to
	.pushsection .fixups, "a", @progbits
	.balign	8
	.quad	\from, \to
	.popsection
	.endm

	.section .text.usercopy, "ax", @progbits
	.balign	4
	.globl	usercopy_start
	.hidden	usercopy_start
usercopy_start:

/*
 * a0: to, a1: from, a2: count. Words only where both are aligned alike: a misaligned access
 * may trap, or be emulated by the firmware.
 */
	.globl	user_copy
	.hidden	user_copy
	.type	user_copy, @function
user_copy:
	open_access
	xor	t1, a0, a1
	andi	t1, t1, 7
	bnez	t1, 5f
	/* Bytes up to a word's boundary, words, and the bytes that are left. */
1:	beqz	a2, 8f
	andi	t1, a0, 7
	beqz	t1, 3f
2:	lb	t2, 0(a1)
20:	sb	t2, 0(a0)
	addi	a0, a0, 1
	addi	a1, a1, 1
	addi	a2, a2, -1
	j	1b
3:	li	t3, 8
4:	bltu	a2, t3, 5f
40:	ld	t2, 0(a1)
41:	sd	t2, 0(a0)
	addi	a0, a0, 8
	addi	a1, a1, 8
	addi	a2, a2, -8
	j	4b
5:	beqz	a2, 8f
6:	lb	t2, 0(a1)
7:	sb	t2, 0(a0)
	addi	a0, a0, 1
	addi	a1, a1, 1
	addi	a2, a2, -1
	j	5b
8:	li	a0, 0
9:	close_access
	ret
10:	li	a0, 1
	j	9b
	fixup	2b, 10b
	fixup	20b, 10b
	fixup	40b, 10b
	fixup	41b, 10b
	fixup	6b, 10b
	fixup	7b, 10b
	.size	user_copy, . - user_copy

	.globl	user_copy_string
	.hidden	user_copy_string
	.type	user_copy_string, @function
user_copy_string:
	open_access
	li	t1, 0
1:	beq	t1, a2, 4f
	add	t2, a1, t1
2:	lbu	t3, 0(t2)
	add	t4, a0, t1
	sb	t3, 0(t4)
	beqz	t3, 3f
	addi	t1, t1, 1
	j	1b
3:	mv	a0, t1
6:	close_access
	ret
4:	li	a0, -2
	j	6b
5:	li	a0, -1
	j	6b
	fixup	2b, 5b
	.size	user_copy_string, . - user_copy_string

	.macro	load name, l, s
	.globl	\name
	.hidden	\name
	.type	\name, @function
\name:
	open_access
1:	\l	t1, 0(a0)
	\s	t1, 0(a1)
	li	a0, 0
2:	close_access
	ret
3:	li	a0, 1
	j	2b
	fixup	1b, 3b
	.size	\name, . - \name
	.endm
	load	user_load32, lw, sw
	load	user_load64, ld, sd

	.macro	store name, s
	.globl	\name
	.hidden	\name
	.type	\name, @function
\name:
	open_access
1:	\s	a1, 0(a0)
	li	a0, 0
2:	close_access
	ret
3:	li	a0, 1
	j	2b
	fixup	1b, 3b
	.size	\name, . - \name
	.endm
	store	user_store32, sw
	store	user_store64, sd

/*
 * a0: at, a1: expected, a2: desired, a3: old. One attempt, so that a program that writes
 * the word without end cannot keep the kernel here. Acquiring and releasing, as a lock of a
 * program's needs. QEMU does not check it.
 */
	.macro	compare_exchange name, lr, sc, s, extend
	.globl	\name
	.hidden	\name
	.type	\name, @function
\name:
	open_access
	\extend
	li	t3, 0
1:	\lr	t1, (a0)
	bne	t1, a1, 3f
2:	\sc	t2, a2, (a0)
	beqz	t2, 3f
	li	t3, 2
3:	\s	t1, 0(a3)
	mv	a0, t3
4:	close_access
	ret
5:	li	a0, 1
	j	4b
	fixup	1b, 5b
	fixup	2b, 5b
	.size	\name, . - \name
	.endm
	/* `lr.w` extends the sign, so the expected word must have it extended too. */
	compare_exchange user_compare_exchange32, lr.w.aqrl, sc.w.rl, sw, "sext.w a1, a1"
	compare_exchange user_compare_exchange64, lr.d.aqrl, sc.d.rl, sd

	.globl	usercopy_end
	.hidden	usercopy_end
usercopy_end:
	.section .note.GNU-stack, "", @progbits
