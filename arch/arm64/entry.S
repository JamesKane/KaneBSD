/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because there is no stack of ours yet and Swift cannot run without one.
 *
 * loader.efi arrives at the physical address it chose, on firmware's identity map or
 * with the MMU off, in the exception level firmware used. x0 is the metadata. Nothing
 * maps the linked address, so everything here is relative to the program counter.
 */
	.section .text.entry, "ax", %progbits
	.globl	_start
	.type	_start, %function
_start:
	msr	daifset, #0xf
	mov	x1, xzr
	adr	x2, _start
	ldr	x3, .Llinked
	adrp	x4, boot_stack_top
	add	x4, x4, :lo12:boot_stack_top
	mov	sp, x4
	mov	x29, xzr
	bl	kernel_main
	udf	#0
	.balign	8
.Llinked:
	.quad	_start
	.size	_start, . - _start

	/* Only amd64's loader looks for this. It is here so that every image has a dynamic symbol. */
	.section .data.kernphys, "awR", %progbits
	.globl	kernphys
	.type	kernphys, %object
	.size	kernphys, 8
	.balign	8
kernphys:
	.quad	0

	.section .bss.boot_stack, "aw", %nobits
	.balign	16
	.globl	boot_stack_bottom, boot_stack_top
	.hidden	boot_stack_bottom, boot_stack_top
boot_stack_bottom:
	.skip	16384
boot_stack_top:
	.section .note.GNU-stack, "", %progbits
