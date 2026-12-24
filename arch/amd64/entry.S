/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because there is no stack of ours yet and Swift cannot run without one.
 *
 * loader.efi arrives in long mode, on its own page tables, at the linked address:
 *	4(%rsp)	metadata (32 bits)
 *	8(%rsp)	end of the kernel (32 bits)
 * Both are offsets from KERNBASE, because the loader takes the upper bits off.
 */
	.set	KERNBASE, 0xffffffff80000000

	.section .text.entry, "ax", @progbits
	.globl	_start
	.type	_start, @function
_start:
	cli
	cld
	movl	4(%rsp), %edi
	movl	8(%rsp), %esi
	movq	$KERNBASE, %rax
	addq	%rax, %rdi
	addq	%rax, %rsi
	/*
	 * Where the image is in memory: the loader's entry for the 2 MiB at KERNBASE + 2 MiB.
	 * Its tables are in the first 4 GiB, which it has mapped one to one.
	 */
	movabsq	$0x000ffffffffff000, %rcx
	movq	%cr3, %rdx
	andq	%rcx, %rdx
	movq	511 * 8(%rdx), %rdx
	andq	%rcx, %rdx
	movq	510 * 8(%rdx), %rdx
	andq	%rcx, %rdx
	movq	1 * 8(%rdx), %rdx
	andq	%rcx, %rdx
	andq	$-0x200000, %rdx
	leaq	boot_stack_top - 16(%rip), %rsp	/* the top words are kept for the switch */
	xorl	%ebp, %ebp
	call	kernel_main
	ud2
	.size	_start, . - _start

/*
 * The loader looks this symbol up. Where it exists, the kernel is taken to run at any
 * physical address, and stays where it was loaded. Without it, the loader copies the
 * kernel to 2 MiB, over whatever the firmware has there.
 */
	.section .data.kernphys, "awR", @progbits
	.globl	kernphys
	.type	kernphys, @object
	.size	kernphys, 8
	.balign	8
kernphys:
	.quad	0

	.section .bss.boot_stack, "aw", @nobits
	/* A slot like that of every other stack: its lower half is the guard. */
	.balign	32768
	.globl	boot_stack_bottom, boot_stack_top
	.hidden	boot_stack_bottom, boot_stack_top
	.skip	16384
boot_stack_bottom:
	.skip	16384
boot_stack_top:
	.section .note.GNU-stack, "", @progbits
