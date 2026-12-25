/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because the copy routines must be their own code, with a fixup at each
 * instruction that touches a program's memory, and because the registers that the kernel
 * does not use have no name in Swift (arch/include/user.h).
 */
#include "amd64.h"
#include "user.h"

/* The area: fs.base, gs.base and the four selectors, then what XSAVE writes. */
#define	AREA_FS_BASE	0
#define	AREA_GS_BASE	8
#define	AREA_DS		16
#define	AREA_ES		18
#define	AREA_FS		20
#define	AREA_GS		22
#define	AREA_STATE	64

#define	MSR_FS_BASE	0xc0000100

	.section .text.user_registers, "ax", @progbits
	.globl	user_registers_save
	.hidden	user_registers_save
	.type	user_registers_save, @function
user_registers_save:
	movw	%ds, AREA_DS(%rdi)
	movw	%es, AREA_ES(%rdi)
	movw	%fs, AREA_FS(%rdi)
	movw	%gs, AREA_GS(%rdi)
	movl	$MSR_FS_BASE, %ecx
	rdmsr
	movl	%eax, AREA_FS_BASE(%rdi)
	movl	%edx, AREA_FS_BASE + 4(%rdi)
	/* The program's %gs base is there while the kernel runs. */
	movl	$AMD64_MSR_KERNEL_GS_BASE, %ecx
	rdmsr
	movl	%eax, AREA_GS_BASE(%rdi)
	movl	%edx, AREA_GS_BASE + 4(%rdi)
	cmpb	$0, amd64_has_xsave(%rip)
	je	1f
	movl	amd64_xcr0(%rip), %eax
	movl	amd64_xcr0 + 4(%rip), %edx
	xsave64	AREA_STATE(%rdi)
	ret
1:	fxsave64 AREA_STATE(%rdi)
	ret
	.size	user_registers_save, . - user_registers_save

	.globl	user_registers_restore
	.hidden	user_registers_restore
	.type	user_registers_restore, @function
user_registers_restore:
	movw	AREA_DS(%rdi), %ds
	movw	AREA_ES(%rdi), %es
	movw	AREA_FS(%rdi), %fs
	/*
	 * A load of %gs sets its base, which is this CPU's area here. So it is made with the
	 * program's base in place. An NMI in between finds its own (trap.S). Loading a
	 * selector changes the base, so the bases are written afterwards.
	 */
	swapgs
	movw	AREA_GS(%rdi), %gs
	swapgs
	movl	$MSR_FS_BASE, %ecx
	movl	AREA_FS_BASE(%rdi), %eax
	movl	AREA_FS_BASE + 4(%rdi), %edx
	wrmsr
	movl	$AMD64_MSR_KERNEL_GS_BASE, %ecx
	movl	AREA_GS_BASE(%rdi), %eax
	movl	AREA_GS_BASE + 4(%rdi), %edx
	wrmsr
	/*
	 * AMD's CPUs leave the x87's last instruction and operand pointers as they are unless
	 * an exception is pending, so the next program could read those of the last one. A
	 * load of our own writes them. QEMU does not show this.
	 */
	fnclex
	emms
	fildl	zero(%rip)
	cmpb	$0, amd64_has_xsave(%rip)
	je	1f
	movl	amd64_xcr0(%rip), %eax
	movl	amd64_xcr0 + 4(%rip), %edx
	xrstor64 AREA_STATE(%rdi)
	ret
1:	fxrstor64 AREA_STATE(%rdi)
	ret
	.size	user_registers_restore, . - user_registers_restore

	.section .rodata.user_registers, "a", @progbits
	.balign	4
zero:	.long	0

/* RFLAGS.AC, where the CPU has SMAP: without it the instructions do not exist. */
	.macro	open_access
	cmpb	$0, amd64_has_smap(%rip)
	je	.Lopen\@
	stac
.Lopen\@:
	.endm
	.macro	close_access
	cmpb	$0, amd64_has_smap(%rip)
	je	.Lclose\@
	clac
.Lclose\@:
	.endm

/* A fault of the instruction at `from` goes on at `to`. */
	.macro	fixup from, to
	.pushsection .fixups, "a", @progbits
	.balign	8
	.quad	\from, \to
	.popsection
	.endm

	.section .text.usercopy, "ax", @progbits
	.globl	usercopy_start
	.hidden	usercopy_start
usercopy_start:

	.globl	user_copy
	.hidden	user_copy
	.type	user_copy, @function
user_copy:
	movq	%rdx, %rcx
	cld
	open_access
1:	rep movsb
	xorl	%eax, %eax
2:	close_access
	ret
3:	movl	$1, %eax
	jmp	2b
	fixup	1b, 3b
	.size	user_copy, . - user_copy

	.globl	user_copy_string
	.hidden	user_copy_string
	.type	user_copy_string, @function
user_copy_string:
	xorl	%eax, %eax
	open_access
1:	cmpq	%rdx, %rax
	je	4f
2:	movb	(%rsi,%rax), %cl
	movb	%cl, (%rdi,%rax)
	testb	%cl, %cl
	je	3f
	incq	%rax
	jmp	1b
3:	close_access
	ret
4:	movq	$-2, %rax
	jmp	3b
5:	movq	$-1, %rax
	jmp	3b
	fixup	2b, 5b
	.size	user_copy_string, . - user_copy_string

	.macro	load name, move, register
	.globl	\name
	.hidden	\name
	.type	\name, @function
\name:
	open_access
1:	\move	(%rdi), \register
	\move	\register, (%rsi)
	xorl	%eax, %eax
2:	close_access
	ret
3:	movl	$1, %eax
	jmp	2b
	fixup	1b, 3b
	.size	\name, . - \name
	.endm
	load	user_load32, movl, %eax
	load	user_load64, movq, %rax

	.macro	store name, move, register
	.globl	\name
	.hidden	\name
	.type	\name, @function
\name:
	open_access
1:	\move	\register, (%rdi)
	xorl	%eax, %eax
2:	close_access
	ret
3:	movl	$1, %eax
	jmp	2b
	fixup	1b, 3b
	.size	\name, . - \name
	.endm
	store	user_store32, movl, %esi
	store	user_store64, movq, %rsi

	/* %rdi: at, %rsi: expected, %rdx: desired, %rcx: old. */
	.macro	compare_exchange name, move, expected, desired, accumulator
	.globl	\name
	.hidden	\name
	.type	\name, @function
\name:
	\move	\expected, \accumulator
	open_access
1:	lock cmpxchg	\desired, (%rdi)
	\move	\accumulator, (%rcx)
	xorl	%eax, %eax
2:	close_access
	ret
3:	movl	$1, %eax
	jmp	2b
	fixup	1b, 3b
	.size	\name, . - \name
	.endm
	compare_exchange user_compare_exchange32, movl, %esi, %edx, %eax
	compare_exchange user_compare_exchange64, movq, %rsi, %rdx, %rax

	.globl	usercopy_end
	.hidden	usercopy_end
usercopy_end:

	.section .data.amd64_features, "aw", @progbits
	.globl	amd64_has_smap, amd64_has_xsave, amd64_xcr0
	.hidden	amd64_has_smap, amd64_has_xsave, amd64_xcr0
	.balign	8
amd64_xcr0:
	.quad	0
amd64_has_smap:
	.byte	0
amd64_has_xsave:
	.byte	0
	.section .note.GNU-stack, "", @progbits
