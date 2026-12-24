/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because there is no stack of ours yet and Swift cannot run without one.
 *
 * loader.efi arrives at the physical address it chose, on firmware's identity map or
 * with paging off, in S-mode. a0 is the metadata. Nothing maps the linked address, so
 * everything here is relative to the program counter.
 */
	.section .text.entry, "ax", @progbits
	.globl	_start
	.type	_start, @function
_start:
	csrci	sstatus, 2
	csrw	sie, zero
	li	a1, 0
	lla	a2, _start
	ld	a3, .Llinked
	lla	sp, boot_stack_top
	mv	fp, zero
	call	kernel_main
	unimp
	.balign	8
.Llinked:
	.quad	_start
	.size	_start, . - _start

	/* Only amd64's loader looks for this. It is here so that every image has a dynamic symbol. */
	.section .data.kernphys, "awR", @progbits
	.globl	kernphys
	.type	kernphys, @object
	.size	kernphys, 8
	.balign	8
kernphys:
	.quad	0

	.section .bss.boot_stack, "aw", @nobits
	.balign	16
	.globl	boot_stack_bottom, boot_stack_top
	.hidden	boot_stack_bottom, boot_stack_top
boot_stack_bottom:
	.skip	16384
boot_stack_top:
	.section .note.GNU-stack, "", @progbits
