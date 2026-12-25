/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because the preprocessor gives these to assembly: what entry.S and start.S both do
 * to a CPU that arrives.
 */
#pragma once
#include "arm64.h"
#include "percpu.h"

#define	SCTLR_OFF_EL1	0x30d00800	/* the bits that must be 1, and nothing on */
#define	SCTLR_OFF_EL2	0x30c50830	/* the same in EL2's own layout, before VHE */
/*
 * MMU, caches, stack alignment check of the kernel and of programs. SPAN is clear: every
 * exception to the kernel sets PSTATE.PAN. And what stock gives a program: its cache's
 * line sizes (UCT), `dc zva` (DZE), cache maintenance (UCI), `wfi` and `wfe`.
 */
#define	SCTLR_ON	0x3455d99d
#define	HCR_VHE		(1 << 40 | 1 << 41 | 1 << 34 | 1 << 31 | 1 << 27)	/* APK API E2H RW TGE */
/* 48-bit addresses and 4 KiB pages in both halves. Walks are cached and inner shareable. */
#define	TCR		(16 | 1 << 8 | 1 << 10 | 3 << 12 | 16 << 16 | 1 << 24 | 1 << 26 | 3 << 28 | 2 << 30)

#ifdef __ASSEMBLER__
/*
 * Masks everything, and leaves the CPU with its MMU off, on SP_EL1, at EL1 or at EL2 with
 * VHE, so that the _EL1 names mean the same from here on. Goes to `fail` at EL2 without
 * VHE. Changes x2 and x23.
 */
.macro	settle_cpu fail
	msr	daifset, #0xf
	msr	spsel, #1			/* firmware may run on SP_EL0 */
	adrp	x2, arm64_early_vectors		/* a trap from here on stops where it is */
	add	x2, x2, :lo12:arm64_early_vectors
	mrs	x23, CurrentEL
	cmp	x23, #(2 << 2)
	b.eq	91f
	msr	vbar_el1, x2
	ldr	x2, =SCTLR_OFF_EL1
	msr	sctlr_el1, x2
	isb
	b	93f

91:	msr	vbar_el2, x2
	ldr	x2, =SCTLR_OFF_EL2
	msr	sctlr_el2, x2
	isb
	mrs	x2, id_aa64mmfr1_el1
	ubfx	x2, x2, #8, #4
	cbz	x2, \fail
	ldr	x2, =HCR_VHE
	msr	hcr_el2, x2
	isb
	msr	cptr_el2, xzr
	msr	cnthctl_el2, xzr
	msr	cntvoff_el2, xzr
	msr	hstr_el2, xzr
	msr	vttbr_el2, xzr
	mrs	x2, id_aa64pfr0_el1
	ubfx	x2, x2, #24, #4
	cbz	x2, 93f				/* no system registers for the GIC */
	mrs	x2, icc_sre_el2
	orr	x2, x2, #1
	orr	x2, x2, #8
	msr	icc_sre_el2, x2
	isb

93:	msr	cpacr_el1, xzr			/* the kernel has no floating point: it traps */
	msr	mdscr_el1, xzr
	msr	oslar_el1, xzr			/* a locked OS lock hides single steps */
	isb
.endm

/* Turns translation on, on these two roots. Changes x2, x3 and x7. */
.macro	mmu_on user_root, kernel_root
	msr	ttbr0_el1, \user_root
	msr	ttbr1_el1, \kernel_root
	ldr	x2, =MAIR_VALUE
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
.endm

/*
 * What names this CPU and its thread, and the vectors. `area` is its struct percpu, at its
 * linked address. A bad access that the CPU reports late can arrive from here on.
 */
.macro	set_cpu_registers area, temporary
	msr	tpidr_el1, \area
	ldr	\temporary, [\area, #PERCPU_THREAD]
	msr	sp_el0, \temporary
	ldr	\temporary, =arm64_vectors
	msr	vbar_el1, \temporary
	isb
	msr	daifclr, #4
.endm
#endif
