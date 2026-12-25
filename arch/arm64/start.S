/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because this code turns translation off and on under itself, or runs before
 * there is a stack. It fills the start page, which is mapped one to one while it is used:
 * by the boot table, and by the start table (docs/lld/kernel-layout.md, From the loader
 * to Swift, and Starting a CPU).
 */
#include "arm64_asm.h"
#include "start.h"

	.section .text.start, "ax", %progbits
	.balign	4096
	.globl	arm64_start_page
	.hidden	arm64_start_page
arm64_start_page:

/*
 * table_switch(root): arch/include/switch.h. Old and new translations of one address must
 * never be live together, since they differ in size. So TTBR1 goes by way of an empty
 * table, from a one-to-one address. QEMU would not notice a wrong order.
 */
	.globl	table_switch
	.type	table_switch, %function
table_switch:
	mrs	x5, daif
	msr	daifset, #0xf			/* no vector can be reached in between */
	dsb	ish				/* the walker sees the new tables */
	ldr	x1, =arm64_empty_table
	at	s1e1r, x1
	isb
	mrs	x1, par_el1
	and	x1, x1, #0x0000fffffffff000
	adr	x2, 1f
	at	s1e1r, x2
	isb
	mrs	x3, par_el1
	and	x3, x3, #0x0000fffffffff000
	and	x4, x2, #0xfff
	orr	x3, x3, x4
	ldr	x4, =2f
	br	x3

1:	msr	ttbr1_el1, x1
	isb
	tlbi	vmalle1
	dsb	nsh
	isb
	msr	ttbr1_el1, x0
	isb
	br	x4

2:	msr	ttbr0_el1, x1
	isb
	tlbi	vmalle1
	dsb	nsh
	isb
	msr	daif, x5
	ret
	.size	table_switch, . - table_switch

/*
 * Where PSCI puts a CPU: MMU off, at the level CPU 0 was entered at, no stack. It touches
 * nothing but its own registers until the start block is its own.
 */
	.globl	secondary_start
	.hidden	secondary_start
	.type	secondary_start, %function
secondary_start:
	settle_cpu refused
	adr	x4, arm64_start_constants
	ldp	x5, x6, [x4]			/* the start table's two roots */
	ldr	x8, [x4, #16]
	mmu_on	x5, x6
	br	x8

secondary_linked:
	/* The kernel's half is enough from here on: the user half goes. */
	ldr	x1, =arm64_empty_table
	at	s1e1r, x1
	isb
	mrs	x1, par_el1
	and	x1, x1, #0x0000fffffffff000
	msr	ttbr0_el1, x1
	isb
	tlbi	vmalle1
	dsb	nsh
	isb

	/* The claim: our hardware id is exchanged for START_ARRIVED, or CPU 0 has given up. */
	mrs	x1, mpidr_el1
	ldr	x2, =0xff00ffffff
	and	x1, x1, x2
	ldr	x3, =arm64_start_block
	ldr	x5, =START_ARRIVED
3:	ldaxr	x4, [x3]
	cmp	x4, x1
	b.ne	refused
	stlxr	w6, x5, [x3]
	cbnz	w6, 3b

	ldr	x0, [x3, #START_AREA]
	ldr	x4, [x3, #START_STACK_TOP]
	sub	x4, x4, #16			/* the top words are kept for the switch */
	mov	sp, x4
	str	x4, [x0, #PERCPU_KERNEL_STACK_TOP]
	set_cpu_registers x0, x4
	mov	x29, xzr
	mov	x30, xzr
	bl	secondary_main

refused:
	msr	daifset, #0xf
4:	wfi
	b	4b
	.size	secondary_start, . - secondary_start
	.ltorg

/* The user half's root and the kernel half's, written by CPU 0, and where to go on. */
	.balign	8
	.globl	arm64_start_constants
	.hidden	arm64_start_constants
arm64_start_constants:
	.quad	0, 0, secondary_linked

	/* One page: this fails to assemble when it is more. */
	.org	arm64_start_page + 4096

	.section .data.start_block, "aw", %progbits
	.balign	8
	.globl	arm64_start_block
	.hidden	arm64_start_block
arm64_start_block:
	.quad	START_NONE, 0, 0

	.section .bss.empty_table, "aw", %nobits
	.balign	4096
	.globl	arm64_empty_table
	.hidden	arm64_empty_table
arm64_empty_table:
	.skip	4096
	.section .note.GNU-stack, "", %progbits
