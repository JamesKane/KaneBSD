/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because there is no stack yet and Swift cannot run without one.
 * It keeps nothing the loader passed: the handoff is M0's second step.
 */
	.section .text.entry, "ax", %progbits
	.globl	_start
	.type	_start, %function
_start:
	msr	daifset, #0xf
	adrp	x0, boot_stack_top
	add	x0, x0, :lo12:boot_stack_top
	mov	sp, x0
	mov	x29, xzr
	bl	kernel_main
	udf	#0
	.size	_start, . - _start

	.section .bss.boot_stack, "aw", %nobits
	.balign	16
boot_stack:
	.skip	16384
boot_stack_top:
	.section .note.GNU-stack, "", %progbits
