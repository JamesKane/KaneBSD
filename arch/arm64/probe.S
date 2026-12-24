/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because the test at boot (image/ArchTest+ARM64.swift) must put a known value
 * in every register around one instruction. arch/include/arm64.h declares these.
 */

/*
 * arm64_probe_*(in, out). `in` has x0 to x30 and then the flags. Every register is loaded
 * from it, the instruction runs, and `out` gets x0 to x30, sp before, sp after and the
 * flags. probe_begin and probe_end are around the instruction.
 */
.macro	probe_begin name, continues=0
	.globl	arm64_probe_\name
	.type	arm64_probe_\name, %function
arm64_probe_\name:
	stp	x29, x30, [sp, #-384]!
	mov	x29, sp
	stp	x19, x20, [sp, #16]
	stp	x21, x22, [sp, #32]
	stp	x23, x24, [sp, #48]
	stp	x25, x26, [sp, #64]
	stp	x27, x28, [sp, #80]
	mov	x2, sp
	stp	x1, x2, [sp, #96]		/* out, and sp before */
	ldr	x2, [x0, #248]
	msr	nzcv, x2
.if \continues
	adr	x2, 90f				/* where the handler sends it on, in x30 */
	str	x2, [x0, #240]
.endif
	ldp	x2, x3, [x0, #16]
	ldp	x4, x5, [x0, #32]
	ldp	x6, x7, [x0, #48]
	ldp	x8, x9, [x0, #64]
	ldp	x10, x11, [x0, #80]
	ldp	x12, x13, [x0, #96]
	ldp	x14, x15, [x0, #112]
	ldp	x16, x17, [x0, #128]
	ldp	x18, x19, [x0, #144]
	ldp	x20, x21, [x0, #160]
	ldp	x22, x23, [x0, #176]
	ldp	x24, x25, [x0, #192]
	ldp	x26, x27, [x0, #208]
	ldp	x28, x29, [x0, #224]
	ldr	x30, [x0, #240]
	ldp	x0, x1, [x0]
.endm

.macro	probe_end name
90:	stp	x0, x1, [sp, #112]
	stp	x2, x3, [sp, #128]
	stp	x4, x5, [sp, #144]
	stp	x6, x7, [sp, #160]
	stp	x8, x9, [sp, #176]
	stp	x10, x11, [sp, #192]
	stp	x12, x13, [sp, #208]
	stp	x14, x15, [sp, #224]
	stp	x16, x17, [sp, #240]
	stp	x18, x19, [sp, #256]
	stp	x20, x21, [sp, #272]
	stp	x22, x23, [sp, #288]
	stp	x24, x25, [sp, #304]
	stp	x26, x27, [sp, #320]
	stp	x28, x29, [sp, #336]
	str	x30, [sp, #352]
	b	probe_return
	.size	arm64_probe_\name, . - arm64_probe_\name
.endm

	.section .text.probe, "ax", %progbits
probe_return:
	mrs	x4, nzcv
	ldr	x0, [sp, #96]
	mov	x1, #0
	add	x2, sp, #112
1:	ldr	x3, [x2, x1, lsl #3]
	str	x3, [x0, x1, lsl #3]
	add	x1, x1, #1
	cmp	x1, #31
	b.ne	1b
	ldr	x3, [sp, #104]
	mov	x2, sp
	stp	x3, x2, [x0, #248]
	str	x4, [x0, #264]
	ldp	x19, x20, [sp, #16]
	ldp	x21, x22, [sp, #32]
	ldp	x23, x24, [sp, #48]
	ldp	x25, x26, [sp, #64]
	ldp	x27, x28, [sp, #80]
	ldp	x29, x30, [sp], #384
	ret

	probe_begin breakpoint
	brk	#1
	probe_end breakpoint

	probe_begin undefined
	udf	#0
	probe_end undefined

	probe_begin system_call
	svc	#0
	probe_end system_call

	/* The handler goes from this one to user_page, and comes back. */
	probe_begin user_trip
	svc	#1
	probe_end user_trip

	probe_begin read
	ldr	x1, [x0]
	probe_end read

	probe_begin write
	str	x1, [x0]
	probe_end write

	probe_begin execute, 1
	br	x0
	probe_end execute

	probe_begin exclusive
	ldxr	x1, [x0]
	probe_end exclusive

	/* brk #2: the handler returns with PSTATE.IL set, and the nop traps. */
	probe_begin illegal_state
	brk	#2
	nop
	probe_end illegal_state

	/* brk #3: the handler turns single step on, and the first nop is stepped. */
	probe_begin step
	brk	#3
	nop
	nop
	probe_end step

	/* x0 is ICC_SGI1R_EL1's value. */
	probe_begin interrupt
	dsb	ishst
	msr	S3_0_C12_C11_5, x0
	dsb	sy
	msr	daifclr, #2
	isb
	nop
	nop
	msr	daifset, #2
	probe_end interrupt

/* x0: save_sp, x1: new_sp, x2: previous, x3: seed, x4: where `returned` goes. */
	.globl	arm64_switch_probe
	.type	arm64_switch_probe, %function
arm64_switch_probe:
	stp	x29, x30, [sp, #-112]!
	stp	x19, x20, [sp, #16]
	stp	x21, x22, [sp, #32]
	stp	x23, x24, [sp, #48]
	stp	x25, x26, [sp, #64]
	stp	x27, x28, [sp, #80]
	stp	x3, x4, [sp, #96]
.macro	load_seed register, number
	add	\register, x3, #\number
.endm
	load_seed x19, 19
	load_seed x20, 20
	load_seed x21, 21
	load_seed x22, 22
	load_seed x23, 23
	load_seed x24, 24
	load_seed x25, 25
	load_seed x26, 26
	load_seed x27, 27
	load_seed x28, 28
	load_seed x29, 29
	bl	context_switch
	ldp	x3, x4, [sp, #96]
	str	x0, [x4]
	mov	x0, #0
.macro	check_seed register, number
	add	x5, x3, #\number
	cmp	\register, x5
	cinc	x0, x0, ne
.endm
	check_seed x19, 19
	check_seed x20, 20
	check_seed x21, 21
	check_seed x22, 22
	check_seed x23, 23
	check_seed x24, 24
	check_seed x25, 25
	check_seed x26, 26
	check_seed x27, 27
	check_seed x28, 28
	check_seed x29, 29
	ldp	x19, x20, [sp, #16]
	ldp	x21, x22, [sp, #32]
	ldp	x23, x24, [sp, #48]
	ldp	x25, x26, [sp, #64]
	ldp	x27, x28, [sp, #80]
	ldp	x29, x30, [sp], #112
	ret
	.size	arm64_switch_probe, . - arm64_switch_probe

	.globl	arm64_fixup_probe
	.type	arm64_fixup_probe, %function
arm64_fixup_probe:
1:	ldr	x0, [x0]
	mov	x0, #0
	ret
2:	mov	x0, #1
	ret
	.size	arm64_fixup_probe, . - arm64_fixup_probe
	.pushsection .fixups, "a", %progbits
	.balign	8
	.quad	1b, 2b
	.popsection

/*
 * A page of its own, which the test maps for EL0. It adds to x1, so that it is seen to
 * have run, and reads what x3 names, which a program may not. The handler skips that.
 */
	.section .text.user_page, "ax", %progbits
	.balign	4096
	.globl	arm64_user_page
	.hidden	arm64_user_page
arm64_user_page:
	add	x1, x1, #1
	ldr	x2, [x3]
	svc	#2
	b	.
	.org	arm64_user_page + 4096

	.section .bss.test_pages, "aw", %nobits
	.balign	4096
	.globl	arm64_test_pages
	.hidden	arm64_test_pages
arm64_test_pages:
	.skip	24 * 4096
	.section .bss.test_stacks, "aw", %nobits
	.balign	32768
	.globl	arm64_test_stacks
	.hidden	arm64_test_stacks
arm64_test_stacks:
	.skip	5 * 32768
	.section .note.GNU-stack, "", %progbits
