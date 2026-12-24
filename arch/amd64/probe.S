/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because testArch must know every register when it provokes a trap, and check
 * every one after it (image/ArchTest+AMD64.swift).
 */
#include "amd64.h"

	.macro	push_preserved
	pushq	%rbp
	pushq	%rbx
	pushq	%r12
	pushq	%r13
	pushq	%r14
	pushq	%r15
	.endm

	.macro	pop_preserved
	popq	%r15
	popq	%r14
	popq	%r13
	popq	%r12
	popq	%rbx
	popq	%rbp
	.endm

/* The 15 registers in the order of the trap frame, from or to an array. */
	.macro	load_all from
	movq	\from + 0(%rip), %rdi
	movq	\from + 8(%rip), %rsi
	movq	\from + 16(%rip), %rdx
	movq	\from + 24(%rip), %rcx
	movq	\from + 32(%rip), %r8
	movq	\from + 40(%rip), %r9
	movq	\from + 48(%rip), %rax
	movq	\from + 56(%rip), %rbx
	movq	\from + 64(%rip), %rbp
	movq	\from + 72(%rip), %r10
	movq	\from + 80(%rip), %r11
	movq	\from + 88(%rip), %r12
	movq	\from + 96(%rip), %r13
	movq	\from + 104(%rip), %r14
	movq	\from + 112(%rip), %r15
	.endm

	.macro	store_all to
	movq	%rdi, \to + 0(%rip)
	movq	%rsi, \to + 8(%rip)
	movq	%rdx, \to + 16(%rip)
	movq	%rcx, \to + 24(%rip)
	movq	%r8, \to + 32(%rip)
	movq	%r9, \to + 40(%rip)
	movq	%rax, \to + 48(%rip)
	movq	%rbx, \to + 56(%rip)
	movq	%rbp, \to + 64(%rip)
	movq	%r10, \to + 72(%rip)
	movq	%r11, \to + 80(%rip)
	movq	%r12, \to + 88(%rip)
	movq	%r13, \to + 96(%rip)
	movq	%r14, \to + 104(%rip)
	movq	%r15, \to + 112(%rip)
	.endm

	.macro	kind number, label
	cmpq	$\number, probe_kind(%rip)
	je	\label
	.endm

/* Waits for the handler to say that the interrupt came, but not for ever. */
	.macro	wait_for_it
.Lwait\@:
	cmpq	$0, amd64_probe_seen(%rip)
	jne	.Lcame\@
	pause
	decq	amd64_probe_spins(%rip)
	jnz	.Lwait\@
.Lcame\@:
	cli
	.endm

	.section .text.amd64_probe, "ax", @progbits
	.globl	amd64_probe
	.hidden	amd64_probe
	.type	amd64_probe, @function
amd64_probe:
	push_preserved
	movq	%rsp, amd64_probe_stack_at(%rip)
	leaq	probe_done(%rip), %rax
	movq	%rax, amd64_probe_resume_at(%rip)
	movq	%rdi, probe_kind(%rip)
	movq	$0, amd64_probe_seen(%rip)
	movq	$100000000, amd64_probe_spins(%rip)
	load_all amd64_probe_in
	kind	0, do_read
	kind	1, do_write
	kind	2, do_execute
	kind	3, do_breakpoint
	kind	4, do_single_step
	kind	5, do_illegal
	kind	6, do_divide
	kind	7, do_machine_check
	kind	8, do_nmi_vector
	kind	9, do_send_msr
	kind	10, do_send_msr_on
	kind	11, do_send_mmio
	kind	12, do_send_mmio_on
	kind	13, do_bad_stack
	ud2
do_read:
	movq	(%rax), %rbx
	jmp	probe_done
do_write:
	movq	%rbx, (%rax)
	jmp	probe_done
do_execute:
	jmpq	*%rax
do_breakpoint:
	std				/* the entry must clear it */
	int3
	jmp	probe_done
do_single_step:
	pushfq
	orq	$0x100, (%rsp)		/* TF: a trap after the next instruction */
	popfq
	nop
	jmp	probe_done
do_illegal:
	ud2
do_divide:
	divq	%rcx
	jmp	probe_done
do_machine_check:
	int	$18
	jmp	probe_done
do_nmi_vector:
	int	$2
	jmp	probe_done
do_send_msr_on:
	sti
do_send_msr:
	mfence
	lfence
	wrmsr
	wait_for_it
	jmp	probe_done
do_send_mmio_on:
	sti
do_send_mmio:
	movl	%eax, (%rbx)
	wait_for_it
	jmp	probe_done
do_bad_stack:
	movq	amd64_probe_bad_stack(%rip), %rsp
	pushq	%rax
	ud2
probe_done:
	store_all amd64_probe_out
	cld
	movq	amd64_probe_stack_at(%rip), %rsp
	pop_preserved
	ret
	.size	amd64_probe, . - amd64_probe

/*
 * %rdi: rip, %rsi: rsp, both of the program. Builds the frame of a trap from it, with the
 * registers of amd64_probe_in, and leaves by the exit path. Interrupts are masked.
 */
	.section .text.amd64_enter_user, "ax", @progbits
	.globl	amd64_enter_user
	.hidden	amd64_enter_user
	.type	amd64_enter_user, @function
amd64_enter_user:
	push_preserved
	movq	%rsp, amd64_probe_stack_at(%rip)
	leaq	user_back(%rip), %rax
	movq	%rax, amd64_probe_resume_at(%rip)
	subq	$FRAME_SIZE, %rsp
	movq	%rdi, FRAME_RIP(%rsp)
	movq	$AMD64_USER_CS, FRAME_CS(%rsp)
	movq	$0x202, FRAME_RFLAGS(%rsp)
	movq	%rsi, FRAME_RSP(%rsp)
	movq	$AMD64_USER_SS, FRAME_SS(%rsp)
	/* The frame begins with the 15, in the order of the array. */
	.set	n, 0
	.rept	15
	movq	amd64_probe_in + n(%rip), %rax
	movq	%rax, n(%rsp)
	.set	n, n + 8
	.endr
	jmp	amd64_trap_return
user_back:
	movq	amd64_probe_stack_at(%rip), %rsp
	pop_preserved
	ret
	.size	amd64_enter_user, . - amd64_enter_user

/* %rdi: save_sp, %rsi: where the other's stack pointer is, %rdx: previous, %rcx: base. */
	.section .text.amd64_switch_probe, "ax", @progbits
	.globl	amd64_switch_probe
	.hidden	amd64_switch_probe
	.type	amd64_switch_probe, @function
amd64_switch_probe:
	push_preserved
	pushq	%rcx			/* and the stack is aligned for the call */
	movq	%rcx, %rbx
	leaq	1(%rcx), %rbp
	leaq	2(%rcx), %r12
	leaq	3(%rcx), %r13
	leaq	4(%rcx), %r14
	leaq	5(%rcx), %r15
	movq	(%rsi), %rsi
	call	context_switch
	popq	%rcx
	cmpq	%rcx, %rbx
	jne	1f
	leaq	1(%rcx), %rdx
	cmpq	%rdx, %rbp
	jne	1f
	leaq	2(%rcx), %rdx
	cmpq	%rdx, %r12
	jne	1f
	leaq	3(%rcx), %rdx
	cmpq	%rdx, %r13
	jne	1f
	leaq	4(%rcx), %rdx
	cmpq	%rdx, %r14
	jne	1f
	leaq	5(%rcx), %rdx
	cmpq	%rdx, %r15
	jne	1f
	jmp	2f
1:
	movq	$-1, %rax
2:
	pop_preserved
	ret
	.size	amd64_switch_probe, . - amd64_switch_probe

	.section .text.amd64_probe_fetch, "ax", @progbits
	.globl	amd64_probe_fetch
	.hidden	amd64_probe_fetch
	.type	amd64_probe_fetch, @function
amd64_probe_fetch:
1:
	movq	(%rdi), %rax
	ret
2:
	movq	$-1, %rax
	ret
	.size	amd64_probe_fetch, . - amd64_probe_fetch
	.section .fixups, "a", @progbits
	.balign	8
	.quad	1b, 2b

/*
 * What runs in user mode, copied to a page of its own: a trap of each kind, and one of
 * them a fault at the address in %rax.
 */
	.section .rodata.amd64_user_code, "a", @progbits
	.globl	amd64_user_code, amd64_user_code_end
	.hidden	amd64_user_code, amd64_user_code_end
amd64_user_code:
	int3
	pushfq
	orq	$0x100, (%rsp)
	popfq
	nop
	movq	(%rax), %rax		/* 3 bytes */
	ud2				/* the last 2 */
amd64_user_code_end:

	.section .bss.amd64_probe, "aw", @nobits
	.balign	8
	.globl	amd64_probe_in, amd64_probe_out, amd64_probe_resume_at, amd64_probe_stack_at
	.globl	amd64_probe_bad_stack, amd64_probe_seen, amd64_probe_spins
	.hidden	amd64_probe_in, amd64_probe_out, amd64_probe_resume_at, amd64_probe_stack_at
	.hidden	amd64_probe_bad_stack, amd64_probe_seen, amd64_probe_spins
amd64_probe_in:
	.skip	15 * 8
amd64_probe_out:
	.skip	15 * 8
amd64_probe_resume_at:
	.skip	8
amd64_probe_stack_at:
	.skip	8
amd64_probe_bad_stack:
	.skip	8
amd64_probe_seen:
	.skip	8
amd64_probe_spins:
	.skip	8
probe_kind:
	.skip	8

	/* Stacks, areas and page tables for the test (ArchTest+AMD64.swift names the pages). */
	.section .bss.amd64_test_memory, "aw", @nobits
	.balign	32768
	.globl	amd64_test_memory
	.hidden	amd64_test_memory
amd64_test_memory:
	.skip	40 * 4096
	.section .note.GNU-stack, "", @progbits
