/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because Swift cannot run before there is a stack at an address that it was
 * linked for. docs/lld/kernel-layout.md, "From the loader to Swift".
 *
 * loader.efi arrives at the physical address it chose, on firmware's identity map or with
 * translation off, in S-mode. a0 is the metadata, a linked address. The loader has zeroed
 * .bss.
 */
#include "percpu.h"
#include "riscv64.h"

#define	TABLE		0x01		/* V */
#define	LEAF		0xcf		/* D A X W R V */
#define	SATP_SV39	(8 << 60)

/* Pages of boot_tables. */
#define	ROOT		0x0000
#define	USER_L1		0x1000
#define	KERNEL_L1	0x2000
#define	TABLES_SIZE	0x3000

	.section .text.entry, "ax", @progbits
	.globl	_start
	.type	_start, @function
_start:
	csrci	sstatus, 2
	csrw	sie, zero
	lla	s0, _start		/* physical, as is everything until `jr` */
	lla	s1, kernel_base
	lla	s2, boot_tables

	/* The metadata lies last. It must be in the one GiB that is mapped below. */
	ld	t0, .Lkernel_base
	sub	t0, a0, t0
	srli	t0, t0, 21
	addi	t0, t0, 2		/* 2 MiB pieces up to it, and one for its length */
	li	t1, 512
	bgtu	t0, t1, stop
	srli	t1, s0, 38
	bnez	t1, stop		/* beyond the user half of Sv39 */

	/* One to one: this 2 MiB. */
	li	t1, USER_L1
	add	t1, t1, s2
	srli	t2, t1, 2
	ori	t2, t2, TABLE
	srli	t3, s0, 30
	slli	t3, t3, 3
	add	t3, t3, s2
	sd	t2, 0(t3)
	srli	t2, s0, 21
	andi	t3, t2, 0x1ff
	slli	t3, t3, 3
	add	t3, t3, t1
	slli	t2, t2, 19
	ori	t2, t2, LEAF
	sd	t2, 0(t3)

	/* The image and what the loader put after it, at the linked address. */
	li	t1, KERNEL_L1
	add	t1, t1, s2
	srli	t2, t1, 2
	ori	t2, t2, TABLE
	li	t3, 0x100 * 8		/* 0xffffffc000000000 is root entry 256 */
	add	t3, t3, s2
	sd	t2, 0(t3)
	srli	t2, s1, 2
	ori	t2, t2, LEAF
	li	t3, 0x200000 >> 2
1:	sd	t2, 0(t1)
	add	t2, t2, t3
	addi	t1, t1, 8
	addi	t0, t0, -1
	bnez	t0, 1b

	ld	t0, .Llinked
	csrw	stvec, t0		/* if the next fetch faults, it arrives there too */
	srli	t1, s2, 12
	li	t2, SATP_SV39
	or	t1, t1, t2
	sfence.vma
	csrw	satp, t1
	sfence.vma
	jr	t0

	.balign	4
linked:
	lla	t0, stop
	csrw	stvec, t0		/* until there are vectors */
	lla	sp, boot_stack_top
	addi	sp, sp, -16		/* the top words are kept for the switch */
	/* CPU 0's area. Its id is 0, as .bss is. */
	lla	tp, cpu0_area
	sd	tp, PERCPU_SELF(tp)
	lla	t0, boot_stack_top - 16		/* below the word that keeps sp */
	sd	t0, PERCPU_KERNEL_STACK_TOP(tp)
	lla	t0, riscv_emergency_stack_top
	sd	t0, PERCPU_EMERGENCY_STACK_TOP(tp)
	csrw	sscratch, zero
	li	t0, RISCV_SSTATUS_FS_VS | RISCV_SSTATUS_SUM
	csrc	sstatus, t0
	lla	t0, trap_vector
	csrw	stvec, t0
	mv	fp, zero
	mv	ra, zero
	li	a1, 0
	mv	a2, s1
	call	kernel_main
	.balign	4
stop:	wfi
	j	stop
	.balign	8
.Lkernel_base:
	.quad	kernel_base
.Llinked:
	.quad	linked
	.size	_start, . - _start

	/* Only amd64's loader looks for this. It is here so that every image has a dynamic symbol. */
	.section .data.kernphys, "awR", @progbits
	.globl	kernphys
	.type	kernphys, @object
	.size	kernphys, 8
	.balign	8
kernphys:
	.quad	0

	.section .bss.boot_tables, "aw", @nobits
	.balign	4096
	.globl	boot_tables
	.hidden	boot_tables
boot_tables:
	.skip	TABLES_SIZE

	/* A slot like that of every other stack: its lower half is the guard. */
	.section .bss.boot_stack, "aw", @nobits
	.balign	32768
	.globl	boot_stack_bottom, boot_stack_top
	.hidden	boot_stack_bottom, boot_stack_top
	.skip	16384
boot_stack_bottom:
	.skip	16384
boot_stack_top:

	.section .bss.riscv_emergency_stack, "aw", @nobits
	.balign	32768
	.globl	riscv_emergency_stack_bottom, riscv_emergency_stack_top
	.hidden	riscv_emergency_stack_bottom, riscv_emergency_stack_top
	.skip	16384
riscv_emergency_stack_bottom:
	.skip	16384
riscv_emergency_stack_top:

	.section .bss.cpu0_area, "aw", @nobits
	.balign	4096
cpu0_area:
	.skip	4096
	.section .note.GNU-stack, "", @progbits
