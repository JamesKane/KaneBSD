/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because there is no stack yet and Swift cannot run without one.
 * It keeps nothing the loader passed: the handoff is M0's second step.
 */
	.section .text.entry, "ax", @progbits
	.globl	_start
	.type	_start, @function
_start:
	cli
	leaq	boot_stack_top(%rip), %rsp
	xorl	%ebp, %ebp
	call	kernel_main
	ud2
	.size	_start, . - _start

	.section .bss.boot_stack, "aw", @nobits
	.balign	16
boot_stack:
	.skip	16384
boot_stack_top:
	.section .note.GNU-stack, "", @progbits
