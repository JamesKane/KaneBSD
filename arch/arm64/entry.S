/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because Swift cannot run before there is a stack at an address that it was
 * linked for. docs/lld/kernel-layout.md, "From the loader to Swift".
 *
 * loader.efi arrives at the physical address it chose, on firmware's identity map or with
 * the MMU off, at EL1 or EL2. x0 is the metadata, a linked address. The loader has zeroed
 * .bss, and has cleaned everything it wrote from the cache to memory.
 */
#include "arm64_asm.h"

#define	TABLE		3
#define	BLOCK_NORMAL	(1 << 10 | 3 << 8 | MAIR_NORMAL << 2 | 1)	/* AF, inner shareable */
#define	BLOCK_DEVICE	(1 << 10 | MAIR_DEVICE << 2 | 1)		/* AF */
#define	NO_EXECUTE	0x60				/* UXN and PXN, from bit 48 on */

/* Pages of boot_tables. The user half's root and its two tables, then the kernel half's. */
#define	USER_L1		0x1000
#define	USER_L2		0x2000
#define	KERNEL_L0	0x3000
#define	KERNEL_L1	0x4000
#define	KERNEL_L2	0x5000
#define	USER_L2_START	0x6000	/* only if the start page is in another GiB */
#define	TABLES_SIZE	0x7000

	.section .text.entry, "ax", %progbits
	.globl	_start
	.type	_start, %function
_start:
	settle_cpu stop

	adrp	x5, kernel_base			/* physical, as is everything until `br` */
	adrp	x6, boot_tables
	adrp	x4, _start

	/* The metadata lies last. It must be in the one GiB that is mapped below. */
	ldr	x3, =kernel_base
	sub	x3, x0, x3
	lsr	x3, x3, #21
	add	x3, x3, #2			/* 2 MiB pieces up to it, and one for its length */
	cmp	x3, #512
	b.hi	stop
	lsr	x9, x4, #39
	cbnz	x9, stop			/* one root entry is all that the user half has */

	/* One to one: this 2 MiB, and the first GiB as devices, for the early console. */
	add	x7, x6, #USER_L1
	orr	x8, x7, #TABLE
	str	x8, [x6]
	mov	x8, #BLOCK_DEVICE
	movk	x8, #NO_EXECUTE, lsl #48
	str	x8, [x7]
	add	x8, x6, #USER_L2
	orr	x8, x8, #TABLE
	lsr	x9, x4, #30
	str	x8, [x7, x9, lsl #3]		/* replaces the devices, if it is the first GiB */
	add	x7, x6, #USER_L2
	mov	x11, #BLOCK_NORMAL
	ubfx	x9, x4, #21, #9
	and	x8, x4, #~0x1fffff
	orr	x8, x8, x11
	str	x8, [x7, x9, lsl #3]

	/* And the 2 MiB with the start page, which table_switch runs from, one to one. */
	adrp	x9, arm64_start_page
	lsr	x10, x9, #39
	cbnz	x10, stop
	and	x8, x9, #~0x1fffff
	orr	x8, x8, x11
	lsr	x10, x9, #30
	cmp	x10, x4, lsr #30
	b.eq	2f
	add	x7, x6, #USER_L2_START
	orr	x12, x7, #TABLE
	add	x13, x6, #USER_L1
	str	x12, [x13, x10, lsl #3]
2:	ubfx	x10, x9, #21, #9
	str	x8, [x7, x10, lsl #3]

	/* The image and what the loader put after it, at the linked address. */
	add	x7, x6, #KERNEL_L0
	add	x8, x6, #KERNEL_L1
	orr	x8, x8, #TABLE
	str	x8, [x7]
	add	x7, x6, #KERNEL_L1
	add	x8, x6, #KERNEL_L2
	orr	x8, x8, #TABLE
	str	x8, [x7]
	add	x7, x6, #KERNEL_L2
	orr	x8, x5, x11
4:	str	x8, [x7], #8
	add	x8, x8, #0x200000
	subs	x3, x3, #1
	b.ne	4b

	/* Written past the cache, which may still hold the zeroes from before. */
	dsb	sy
	mrs	x8, ctr_el0
	ubfx	x8, x8, #16, #4
	mov	x9, #4
	lsl	x9, x9, x8			/* the smallest line */
	mov	x7, x6
	add	x8, x6, #TABLES_SIZE
5:	dc	ivac, x7
	add	x7, x7, x9
	cmp	x7, x8
	b.lo	5b
	dsb	sy

	add	x8, x6, #KERNEL_L0
	mmu_on	x6, x8
	ldr	x2, =linked
	br	x2

linked:
	ldr	x2, =boot_stack_top
	sub	sp, x2, #16			/* the top words are kept for the switch */

	/* CPU 0's area. It has no thread yet, and its number is the 0 that is there. */
	ldr	x3, =boot_percpu
	str	x3, [x3, #PERCPU_SELF]
	mrs	x4, mpidr_el1
	and	x4, x4, #0xffffff
	str	w4, [x3, #PERCPU_HARDWARE_ID_LOW]
	mov	x4, sp				/* the end, less the top words */
	str	x4, [x3, #PERCPU_KERNEL_STACK_TOP]
	ldr	x4, =arm64_emergency_stack_top
	str	x4, [x3, #PERCPU_EMERGENCY_STACK_TOP]
	set_cpu_registers x3, x4

	mov	x29, xzr
	mov	x30, xzr
	mov	x1, xzr
	mov	x2, x5
	bl	kernel_main
stop:	wfi
	b	stop
	.ltorg
	.size	_start, . - _start

/* Until the real vectors: every trap stays here, where a debugger finds it. */
	.balign	2048
	.globl	arm64_early_vectors
	.hidden	arm64_early_vectors
arm64_early_vectors:
	.rept	16
	.balign	128
	b	.
	.endr

	/* Only amd64's loader looks for this. It is here so that every image has a dynamic symbol. */
	.section .data.kernphys, "awR", %progbits
	.globl	kernphys
	.type	kernphys, %object
	.size	kernphys, 8
	.balign	8
kernphys:
	.quad	0

	.section .bss.boot_tables, "aw", %nobits
	.balign	4096
boot_tables:
	.skip	TABLES_SIZE

	/*
	 * CPU 0's area, first stack and emergency stack, each a slot like that of every
	 * stack: its lower half is the guard.
	 */
	.section .bss.boot_slots, "aw", %nobits
	.balign	32768
	.globl	boot_stack_bottom, boot_stack_top
	.hidden	boot_stack_bottom, boot_stack_top
	.skip	16384
boot_stack_bottom:
	.skip	16384
boot_stack_top:
	.globl	arm64_emergency_stack_bottom, arm64_emergency_stack_top
	.hidden	arm64_emergency_stack_bottom, arm64_emergency_stack_top
	.skip	16384
arm64_emergency_stack_bottom:
	.skip	16384
arm64_emergency_stack_top:
	.skip	16384
boot_percpu:
	.skip	16384
	.section .note.GNU-stack, "", %progbits
