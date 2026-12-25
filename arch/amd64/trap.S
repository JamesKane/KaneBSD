/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because a trap arrives on a stack with no frame, and Swift cannot save the
 * registers of what it interrupted. All of it is in .text.trap, so that it can be mapped
 * alone while programs run.
 */
#include "amd64.h"
#include "user.h"

	/* Every register, into the frame at %rsp, and the selectors. */
	.macro	save_registers
	subq	$FRAME_TRAPNO + 16, %rsp
	movq	%rdi, FRAME_RDI(%rsp)
	movq	%rsi, FRAME_RSI(%rsp)
	movq	%rdx, FRAME_RDX(%rsp)
	movq	%rcx, FRAME_RCX(%rsp)
	movq	%r8, FRAME_R8(%rsp)
	movq	%r9, FRAME_R9(%rsp)
	movq	%rax, FRAME_RAX(%rsp)
	movq	%rbx, FRAME_RBX(%rsp)
	movq	%rbp, FRAME_RBP(%rsp)
	movq	%r10, FRAME_R10(%rsp)
	movq	%r11, FRAME_R11(%rsp)
	movq	%r12, FRAME_R12(%rsp)
	movq	%r13, FRAME_R13(%rsp)
	movq	%r14, FRAME_R14(%rsp)
	movq	%r15, FRAME_R15(%rsp)
	/* The stub pushed the vector where the frame has its flags. */
	movq	FRAME_FLAGS(%rsp), %rax
	movl	%eax, FRAME_TRAPNO(%rsp)
	movl	$0, FRAME_FLAGS(%rsp)
	movw	%fs, FRAME_FS(%rsp)
	movw	%gs, FRAME_GS(%rsp)
	movw	%es, FRAME_ES(%rsp)
	movw	%ds, FRAME_DS(%rsp)
	movq	$0, FRAME_ADDR(%rsp)
	/* C expects it clear, and the interrupted code may have set it. */
	cld
	.endm

	/*
	 * A gate leaves RFLAGS.AC, which opens a program's pages to the kernel: a program may
	 * set it, and so may a copy that this trap interrupts. The frame keeps what it was.
	 */
	.macro	close_access
	cmpb	$0, amd64_has_smap(%rip)
	je	.Lclosed\@
	clac
.Lclosed\@:
	.endm

	.macro	restore_registers
	movq	FRAME_RDI(%rsp), %rdi
	movq	FRAME_RSI(%rsp), %rsi
	movq	FRAME_RDX(%rsp), %rdx
	movq	FRAME_RCX(%rsp), %rcx
	movq	FRAME_R8(%rsp), %r8
	movq	FRAME_R9(%rsp), %r9
	movq	FRAME_RAX(%rsp), %rax
	movq	FRAME_RBX(%rsp), %rbx
	movq	FRAME_RBP(%rsp), %rbp
	movq	FRAME_R10(%rsp), %r10
	movq	FRAME_R11(%rsp), %r11
	movq	FRAME_R12(%rsp), %r12
	movq	FRAME_R13(%rsp), %r13
	movq	FRAME_R14(%rsp), %r14
	movq	FRAME_R15(%rsp), %r15
	addq	$FRAME_RIP, %rsp
	.endm

	/*
	 * Calls trap_enter with the frame at %rsp, which is left in %rbx. Below it goes a
	 * frame record of the interrupted code, so that a backtrace from any handler runs on
	 * into that code. From a program there is none to run into.
	 */
	.macro	call_swift
	movq	%rsp, %rbx
	subq	$16, %rsp
	xorl	%eax, %eax
	testb	$3, FRAME_CS(%rbx)
	jnz	.Lno_record\@
	movq	FRAME_RBP(%rbx), %rax
.Lno_record\@:
	movq	%rax, (%rsp)
	movq	FRAME_RIP(%rbx), %rax
	movq	%rax, 8(%rsp)
	movq	%rsp, %rbp
	movq	%rbx, %rdi
	call	trap_enter
	movq	%rbx, %rsp
	.endm

	.section .text.trap, "ax", @progbits

/*
 * One stub of 16 bytes for each vector. It leaves the same words on the stack for every
 * one: the CPU pushes an error code for some, and the stub a 0 for the rest.
 */
	.balign	16
	.globl	amd64_trap_stubs
	.hidden	amd64_trap_stubs
amd64_trap_stubs:
	.altmacro
	.macro	stub vector
	.balign	16
	.if	(\vector != 8) && ((\vector < 10) || (\vector > 14)) && (\vector != 17) && (\vector != 21) && (\vector != 29) && (\vector != 30)
	pushq	$0
	.endif
	pushq	$\vector
	.if	(\vector == 1) || (\vector == 2) || (\vector == 8) || (\vector == 18)
	jmp	emergency_entry
	.else
	jmp	common_entry
	.endif
	.endm
	.set	vector, 0
	.rept	256
	stub	%vector
	.set	vector, vector + 1
	.endr
	.noaltmacro

/*
 * Every vector without a stack of its own. The CPU is on the stack that the TSS names if
 * it came from a program, and on the one it was on otherwise.
 *
 * %gs is this CPU's area in the kernel, and the program's otherwise. So a trap from a
 * program exchanges it. One case more: iretq to a program faults in the kernel with the
 * program's %gs already there.
 *
 * An NMI, a machine check or a debug trap may arrive between any two instructions here and
 * at the exit. Their handlers find %gs as it is, whatever that is, and put it back.
 */
	.type	common_entry, @function
common_entry:
	save_registers
	testb	$3, FRAME_CS(%rsp)
	jnz	1f
	leaq	amd64_user_iretq(%rip), %rax
	cmpq	%rax, FRAME_RIP(%rsp)
	jne	2f
1:
	swapgs
2:
	/*
	 * No speculation past the branches above with the other %gs. QEMU does not show
	 * this.
	 */
	lfence
	close_access
enter_on_thread_stack:
	/* Read before anything can fault again. An NMI in between puts CR2 back. */
	cmpl	$14, FRAME_TRAPNO(%rsp)
	jne	3f
	movq	%cr2, %rax
	movq	%rax, FRAME_ADDR(%rsp)
3:
	call_swift

/* Restores the frame at %rsp. */
	.globl	amd64_trap_return
	.hidden	amd64_trap_return
amd64_trap_return:
	/* An interrupt after swapgs would be taken as one from the kernel. */
	cli
	testb	$3, FRAME_CS(%rsp)
	jnz	to_user
	/* Back to an iretq that goes to a program: it needs the program's %gs again. */
	leaq	amd64_user_iretq(%rip), %rax
	cmpq	%rax, FRAME_RIP(%rsp)
	je	to_user
	restore_registers
	iretq
to_user:
	/*
	 * `sysretq` for a frame that `syscall` made and nobody changed but for its result.
	 * Never with a %rip that is not canonical: it would fault in the kernel with the
	 * program's %rsp. Nor with TF or RF, whose trap may then come before the program.
	 */
	cmpl	$AMD64_SYSCALL_VECTOR, FRAME_TRAPNO(%rsp)
	jne	1f
	cmpl	$0, FRAME_FLAGS(%rsp)
	jne	1f
	testl	$0x10100, FRAME_RFLAGS(%rsp)
	jnz	1f
	movq	FRAME_RIP(%rsp), %rax
	shrq	$47, %rax
	jnz	1f
	movq	FRAME_RDI(%rsp), %rdi
	movq	FRAME_RSI(%rsp), %rsi
	movq	FRAME_RDX(%rsp), %rdx
	movq	FRAME_RAX(%rsp), %rax
	movq	FRAME_RBX(%rsp), %rbx
	movq	FRAME_RBP(%rsp), %rbp
	movq	FRAME_R12(%rsp), %r12
	movq	FRAME_R13(%rsp), %r13
	movq	FRAME_R14(%rsp), %r14
	movq	FRAME_R15(%rsp), %r15
	/* What `sysretq` takes, and zeros for what else the kernel has used, as on stock. */
	movq	FRAME_RFLAGS(%rsp), %r11
	movq	FRAME_RIP(%rsp), %rcx
	xorl	%r8d, %r8d
	xorl	%r9d, %r9d
	xorl	%r10d, %r10d
	movq	FRAME_RSP(%rsp), %rsp
	swapgs
	sysretq
1:
	restore_registers
	swapgs
	.globl	amd64_user_iretq
	.hidden	amd64_user_iretq
amd64_user_iretq:
	iretq
/*
 * What `syscall` arrives at, with interrupts masked, the program's %gs and %rsp, its %rip
 * in %rcx and its flags in %r11. SFMASK has cleared TF, IF, DF, IOPL, NT and AC. The frame
 * is that of a trap, so that whoever looks at it need not ask how the thread came.
 */
	.globl	amd64_syscall_entry
	.hidden	amd64_syscall_entry
amd64_syscall_entry:
	swapgs
	movq	%rsp, %gs:PERCPU_SCRATCH
	movq	%gs:PERCPU_PORT, %rsp
	movq	(%rsp), %rsp
	pushq	$AMD64_USER_SS
	pushq	%gs:PERCPU_SCRATCH
	pushq	%r11
	pushq	$AMD64_USER_CS
	pushq	%rcx
	/* The length of `syscall`, by which a restart goes back over it. */
	pushq	$2
	pushq	$AMD64_SYSCALL_VECTOR
	/* The fourth argument has %rcx's place in the frame, as on stock. */
	movq	%r10, %rcx
	save_registers
	jmp	enter_on_thread_stack

/* %rdi: a program's frame (user.h). */
	.globl	user_return
	.hidden	user_return
user_return:
	movq	%rdi, %rsp
	jmp	amd64_trap_return
	.size	common_entry, . - common_entry

/*
 * Debug, NMI, double fault and machine check, each on a stack of its own. They can arrive
 * where %gs is not ours yet or not ours any more, so they do not look: the CPU's area is at
 * the top of their stack, and %gs is put back as it was. KERNEL_GS_BASE is not touched.
 */
	.type	emergency_entry, @function
emergency_entry:
	save_registers
	close_access
	/*
	 * A program's single step is the thread's business, on the thread's stack. It may be
	 * preempted there.
	 */
	cmpl	$1, FRAME_TRAPNO(%rsp)
	jne	1f
	testb	$3, FRAME_CS(%rsp)
	jz	1f
	swapgs
	lfence
	movq	%gs:PERCPU_PORT, %rax
	movq	(%rax), %rdi
	andq	$-16, %rdi
	subq	$FRAME_SIZE, %rdi
	movq	%rsp, %rsi
	movq	%rdi, %rsp
	movl	$FRAME_SIZE / 8, %ecx
	rep movsq
	jmp	enter_on_thread_stack
1:
	movl	$AMD64_MSR_GS_BASE, %ecx
	rdmsr
	shlq	$32, %rdx
	orq	%rdx, %rax
	movq	%rax, %r12
	/* The frame ends where the stack started, and the area's address is there. */
	movq	FRAME_SIZE(%rsp), %rax
	movq	%rax, %rdx
	shrq	$32, %rdx
	wrmsr
	/*
	 * The CPU starts at the top of this stack again if the same vector comes while this
	 * one is handled, over the frames that are there. Nothing is left to do then.
	 */
	movl	FRAME_TRAPNO(%rsp), %r14d
	btsq	%r14, %gs:PERCPU_ON_EMERGENCY_STACK
	jc	halt_for_good
	/* A fault in the handler must not change what the interrupted code finds in CR2. */
	movq	%cr2, %r13
	call_swift
	btrq	%r14, %gs:PERCPU_ON_EMERGENCY_STACK
	movq	%r13, %cr2
	movl	$AMD64_MSR_GS_BASE, %ecx
	movq	%r12, %rax
	movq	%r12, %rdx
	shrq	$32, %rdx
	wrmsr
	restore_registers
	iretq
halt_for_good:
	cli
	hlt
	jmp	halt_for_good
	.size	emergency_entry, . - emergency_entry

	/* One table for every CPU, filled by CPU 0 before it is loaded. */
	.section .bss.amd64_idt, "aw", @nobits
	.balign	16
	.globl	amd64_idt
	.hidden	amd64_idt
amd64_idt:
	.skip	256 * 16

	.section .data.amd64_idtr, "aw", @progbits
	.globl	amd64_idtr
	.hidden	amd64_idtr
amd64_idtr:
	.word	256 * 16 - 1
	.quad	amd64_idt
	.section .note.GNU-stack, "", @progbits
