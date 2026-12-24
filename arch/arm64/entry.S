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
#define	SCTLR_OFF_EL1	0x30d00800	/* the bits that must be 1, and nothing on */
#define	SCTLR_OFF_EL2	0x30c50830	/* the same in EL2's own layout, before VHE */
#define	SCTLR_ON	0x30d0198d	/* MMU, caches, stack alignment check */
#define	HCR_VHE		(1 << 40 | 1 << 41 | 1 << 34 | 1 << 31 | 1 << 27)	/* APK API E2H RW TGE */
#define	MAIR		0xff00		/* 0: device nGnRnE. 1: normal, write-back */
/* 48-bit addresses and 4 KiB pages in both halves. Walks are cached and inner shareable. */
#define	TCR		(16 | 1 << 8 | 1 << 10 | 3 << 12 | 16 << 16 | 1 << 24 | 1 << 26 | 3 << 28 | 2 << 30)

#define	TABLE		3
#define	BLOCK_NORMAL	(1 << 10 | 3 << 8 | 1 << 2 | 1)	/* AF, inner shareable, attribute 1 */
#define	BLOCK_DEVICE	(1 << 10 | 1)			/* AF, attribute 0 */
#define	NO_EXECUTE	0x60				/* UXN and PXN, from bit 48 on */

/* Pages of boot_tables. The user half's root and its two tables, then the kernel half's. */
#define	USER_L1		0x1000
#define	USER_L2		0x2000
#define	KERNEL_L0	0x3000
#define	KERNEL_L1	0x4000
#define	KERNEL_L2	0x5000
#define	TABLES_SIZE	0x6000

	.section .text.entry, "ax", %progbits
	.globl	_start
	.type	_start, %function
_start:
	msr	daifset, #0xf
	msr	spsel, #1			/* firmware may run on SP_EL0 */
	mrs	x23, CurrentEL
	cmp	x23, #(2 << 2)
	b.eq	1f
	ldr	x2, =SCTLR_OFF_EL1
	msr	sctlr_el1, x2
	isb
	b	3f

	/* At EL2: turn VHE on. From then on the _EL1 names reach EL2's registers. */
1:	ldr	x2, =SCTLR_OFF_EL2
	msr	sctlr_el2, x2
	isb
	mrs	x2, id_aa64mmfr1_el1
	ubfx	x2, x2, #8, #4
	cbz	x2, stop			/* no VHE */
	ldr	x2, =HCR_VHE
	msr	hcr_el2, x2
	isb
	msr	cptr_el2, xzr			/* floating point traps */
	msr	cnthctl_el2, xzr
	msr	cntvoff_el2, xzr
	msr	hstr_el2, xzr
	msr	vttbr_el2, xzr
	mrs	x2, id_aa64pfr0_el1
	ubfx	x2, x2, #24, #4
	cbz	x2, 3f				/* no system registers for the GIC */
	mrs	x2, icc_sre_el2
	orr	x2, x2, #1
	orr	x2, x2, #8
	msr	icc_sre_el2, x2
	isb

3:	adrp	x5, kernel_base			/* physical, as is everything until `br` */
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

	msr	ttbr0_el1, x6
	add	x7, x6, #KERNEL_L0
	msr	ttbr1_el1, x7
	ldr	x2, =MAIR
	msr	mair_el1, x2
	ldr	x2, =TCR
	mrs	x3, id_aa64mmfr0_el1
	and	x3, x3, #0xf
	mov	x7, #5
	cmp	x3, x7
	csel	x3, x3, x7, lo			/* at most 48 bits of physical address */
	bfi	x2, x3, #32, #3
	msr	tcr_el1, x2
	isb
	tlbi	vmalle1				/* with VHE this is EL2's own */
	dsb	nsh
	ic	iallu
	dsb	nsh
	isb
	ldr	x2, =SCTLR_ON
	msr	sctlr_el1, x2
	isb
	ldr	x2, =linked
	br	x2

linked:
	ldr	x2, =boot_stack_top
	sub	sp, x2, #16			/* the top words are kept for the switch */
	mov	x29, xzr
	mov	x30, xzr
	mov	x1, xzr
	mov	x2, x5
	bl	kernel_main
stop:	wfi
	b	stop
	.ltorg
	.size	_start, . - _start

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

	/* A slot like that of every other stack: its lower half is the guard. */
	.section .bss.boot_stack, "aw", %nobits
	.balign	32768
	.globl	boot_stack_bottom, boot_stack_top
	.hidden	boot_stack_bottom, boot_stack_top
	.skip	16384
boot_stack_bottom:
	.skip	16384
boot_stack_top:
	.section .note.GNU-stack, "", %progbits
