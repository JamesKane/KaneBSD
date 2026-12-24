/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because a CPU that starts is in real mode with no stack, because loading a
 * CPU's tables changes %cs, and because the change of page tables must be one instruction
 * among code that both map.
 */
#include "amd64.h"
#include "start.h"

/*
 * %rdi: a CPU's area, filled by amd64_area_init. Puts it and the vectors to use: GDT, TSS,
 * IDT, PAT and %gs. Changes only %rax, %rcx and %rdx.
 */
	.section .text.amd64_cpu_load, "ax", @progbits
	.globl	amd64_cpu_load
	.hidden	amd64_cpu_load
	.type	amd64_cpu_load, @function
amd64_cpu_load:
	subq	$16, %rsp
	movw	$AMD64_GDT_ENTRIES * 8 - 1, (%rsp)
	leaq	AMD64_AREA_GDT(%rdi), %rax
	movq	%rax, 2(%rsp)
	lgdt	(%rsp)
	addq	$16, %rsp
	/* The selectors in use name entries of the old table. */
	pushq	$AMD64_KERNEL_CS
	leaq	1f(%rip), %rax
	pushq	%rax
	lretq
1:
	movl	$AMD64_KERNEL_SS, %eax
	movl	%eax, %ds
	movl	%eax, %es
	movl	%eax, %ss
	xorl	%eax, %eax
	movl	%eax, %fs
	movl	%eax, %gs		/* before GS_BASE: this may clear the base */
	movl	$AMD64_TSS_SELECTOR, %eax
	ltr	%ax
	/*
	 * The types of PA1 and of PA4 to PA7 change. Nothing is mapped with them yet, and
	 * the reload of CR3 drops what was walked. QEMU does not check this.
	 */
	movl	$AMD64_MSR_PAT, %ecx
	movl	$AMD64_PAT_LOW, %eax
	movl	$AMD64_PAT_HIGH, %edx
	wrmsr
	movq	%cr3, %rax
	movq	%rax, %cr3
	movl	$AMD64_MSR_GS_BASE, %ecx
	movq	%rdi, %rax
	movq	%rdi, %rdx
	shrq	$32, %rdx
	wrmsr
	movl	$AMD64_MSR_KERNEL_GS_BASE, %ecx
	xorl	%eax, %eax
	xorl	%edx, %edx
	wrmsr
	/* Last: a trap needs all of the above. */
	lidt	amd64_idtr(%rip)
	ret
	.size	amd64_cpu_load, . - amd64_cpu_load

/* %rdi: root_physical (switch.h). The loader's entries are not global. */
	.section .text.table_switch, "ax", @progbits
	.globl	table_switch
	.type	table_switch, @function
table_switch:
	movq	%rdi, %cr3
	ret
	.size	table_switch, . - table_switch

/*
 * %rdi: where the start page can be written, %rsi: its physical address, %rdx: the start
 * table's root. Copies the code below and writes what it cannot know by itself. All of it
 * is written before a CPU is asked to start, and never after.
 */
	.section .text.amd64_start_install, "ax", @progbits
	.globl	amd64_start_install
	.hidden	amd64_start_install
	.type	amd64_start_install, @function
amd64_start_install:
	movq	%rdi, %r8
	movq	%rsi, %r9
	movq	%rdx, %r10
	leaq	start_begin(%rip), %rsi
	movl	$start_end - start_begin, %ecx
	rep movsb
	leal	start_gdt - start_begin(%r9), %eax
	movl	%eax, start_gdtr - start_begin + 2(%r8)
	leal	start32 - start_begin(%r9), %eax
	movl	%eax, start_jump32 - start_begin(%r8)
	leal	start64 - start_begin(%r9), %eax
	movl	%eax, start_jump64 - start_begin(%r8)
	movl	%r10d, start_root - start_begin(%r8)
	ret
	.size	amd64_start_install, . - amd64_start_install

/*
 * What runs from the start page. INIT and SIPI leave the CPU in real mode at its first
 * byte: %cs is the page's address >> 4 and %ip is 0. So addresses here are offsets from
 * start_begin, and %ebx is where that is.
 */
	.section .rodata.start, "a", @progbits
	.balign	16
start_begin:
	.code16
	cli
	cld
	movw	%cs, %ax
	movw	%ax, %ds
	xorl	%ebx, %ebx
	movw	%cs, %bx
	shll	$4, %ebx
	lgdtl	start_gdtr - start_begin
	movl	%cr0, %eax
	orl	$1, %eax		/* protected mode */
	movl	%eax, %cr0
	ljmpl	*(start_jump32 - start_begin)

	.code32
start32:
	movl	$0x10, %eax
	movl	%eax, %ds
	movl	$AMD64_CR4, %eax
	movl	%eax, %cr4
	movl	(start_root - start_begin)(%ebx), %eax
	movl	%eax, %cr3
	/* NX must be on before an entry of the start table that has it is walked. */
	movl	$AMD64_MSR_EFER, %ecx
	rdmsr
	orl	$AMD64_EFER_LME | AMD64_EFER_NXE, %eax
	wrmsr
	/*
	 * Paging, and with it long mode. The whole register is written: INIT leaves the
	 * caches off.
	 */
	movl	$AMD64_CR0, %eax
	movl	%eax, %cr0
	ljmpl	*(start_jump64 - start_begin)(%ebx)

	.code64
start64:
	movq	start_linked(%rip), %rax
	jmpq	*%rax

	.balign	8
start_gdt:
	.quad	0
	.quad	0x00cf9b000000ffff	/* 0x08: 32-bit code */
	.quad	0x00cf93000000ffff	/* 0x10: data */
	.quad	0x00af9b000000ffff	/* 0x18: 64-bit code */
start_gdtr:
	.word	4 * 8 - 1
	.long	0			/* written by amd64_start_install */
start_jump32:
	.long	0			/* written by amd64_start_install */
	.word	0x08
start_jump64:
	.long	0			/* written by amd64_start_install */
	.word	0x18
	/* The two constants beside the code. */
	.balign	8
start_root:
	.long	0			/* written by amd64_start_install */
	.balign	8
start_linked:
	.quad	secondary_start
start_end:

/*
 * At the linked address, on the start table, without a stack. The claim comes first: a CPU
 * that is not the one asked for, or comes too late, touches nothing.
 */
	.section .text.secondary_start, "ax", @progbits
	.type	secondary_start, @function
secondary_start:
	/* This CPU's APIC id, in %r8: as amd64_apic_id has it. */
	xorl	%eax, %eax
	cpuid
	cmpl	$0xb, %eax
	jb	1f
	movl	$0xb, %eax
	xorl	%ecx, %ecx
	cpuid
	testl	%ebx, %ebx
	jz	1f
	movl	%edx, %r8d
	jmp	2f
1:
	movl	$1, %eax
	cpuid
	shrl	$24, %ebx
	movl	%ebx, %r8d
2:
	movq	%r8, %rax
	movq	$START_ARRIVED, %rcx
	lock cmpxchgq %rcx, amd64_start_block + START_EXPECTED(%rip)
	jne	not_asked_for

	movq	amd64_start_block + START_STACK_TOP(%rip), %rsp
	subq	$16, %rsp		/* the top words are kept for the switch */
	movq	amd64_start_block + START_AREA(%rip), %rdi
	call	amd64_cpu_load
	movq	%rsp, %gs:PERCPU_KERNEL_STACK_TOP
	movq	%gs:PERCPU_PORT, %rax
	movq	%rsp, (%rax)
	xorl	%ebp, %ebp
	call	secondary_main
	ud2
not_asked_for:
	cli
	hlt
	jmp	not_asked_for
	.size	secondary_start, . - secondary_start

	/* Not .bss: 0 is a hardware id, and no CPU is asked for yet. */
	.section .data.amd64_start_block, "aw", @progbits
	.globl	amd64_start_block
	.hidden	amd64_start_block
	.balign	8
amd64_start_block:
	.quad	START_NONE, 0, 0
	/* amd64.h. */
	.section .bss.amd64_apic_page, "aw", @nobits
	.globl	amd64_apic_page
	.hidden	amd64_apic_page
	.balign	8
amd64_apic_page:
	.skip	8
	.section .note.GNU-stack, "", @progbits
