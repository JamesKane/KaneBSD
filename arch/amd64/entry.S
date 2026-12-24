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
#include "amd64.h"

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
	/* What kernel_main is given waits in registers that the calls below preserve. */
	movq	%rdi, %r12
	movq	%rsi, %r13
	movq	%rdx, %r14
	movq	%rdi, amd64_boot_metadata(%rip)

	/*
	 * The final tables forbid execution by a bit that is reserved, and faults, on a CPU
	 * without NX. There is no console to say so.
	 */
	movl	$0x80000000, %eax
	cpuid
	cmpl	$0x80000001, %eax
	jb	no_nx
	movl	$0x80000001, %eax
	cpuid
	btl	$20, %edx
	jnc	no_nx
	movl	$AMD64_MSR_EFER, %ecx
	rdmsr
	orl	$AMD64_EFER_NXE, %eax
	wrmsr
	movq	%cr0, %rax
	movl	$AMD64_CR0, %ecx
	orq	%rcx, %rax
	movq	%rax, %cr0
	movq	%cr4, %rax
	orq	$AMD64_CR4, %rax
	andq	$~AMD64_CR4_OFF, %rax
	movq	%rax, %cr4

	/* CPU 0's area and the vectors, then the registers that point at them. */
	call	amd64_boot_cpu
	movq	%rax, %rdi
	call	amd64_cpu_load
	/* Traps from programs start where this stack does, until there are threads. */
	leaq	boot_stack_top - 16(%rip), %rax
	movq	%rax, %gs:PERCPU_KERNEL_STACK_TOP
	movq	%gs:PERCPU_PORT, %rcx
	movq	%rax, (%rcx)

	movq	%r12, %rdi
	movq	%r13, %rsi
	movq	%r14, %rdx
	call	kernel_main
	ud2
no_nx:
	cli
	hlt
	jmp	no_nx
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

	/* The metadata as it was passed, for who reads more of it than kernel_main does. */
	.section .data.amd64_boot_metadata, "aw", @progbits
	.globl	amd64_boot_metadata
	.hidden	amd64_boot_metadata
	.balign	8
amd64_boot_metadata:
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

	/* Four slots: double fault, NMI, machine check and debug. */
	.section .bss.emergency_stacks, "aw", @nobits
	.balign	32768
	.globl	amd64_emergency_stacks
	.hidden	amd64_emergency_stacks
amd64_emergency_stacks:
	.skip	4 * 32768

	.section .bss.boot_area, "aw", @nobits
	.balign	64
	.globl	amd64_boot_area
	.hidden	amd64_boot_area
amd64_boot_area:
	.skip	AMD64_AREA_SIZE
	.section .note.GNU-stack, "", @progbits
