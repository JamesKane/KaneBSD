/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because the kernel says what is in every register. The program of the signal
 * tests (image/SignalDeliveryTest.swift). The kernel sets its
 * registers and looks at them, so it only has to call, to take a handler's `ret`, and to
 * be the code that a handler returns to. It is copied into a program's page.
 */
#include "user.h"

	.macro	system number
	movq	$\number, %rax
	syscall
	.endm

	.section .rodata.user_signals, "a", @progbits
	.globl	user_signals, user_signals_handler, user_signals_code, user_signals_fault
	.globl	user_signals_illegal, user_signals_end
	.hidden	user_signals, user_signals_handler, user_signals_code, user_signals_fault
	.hidden	user_signals_illegal, user_signals_end
user_signals:
	system	USER_CALL_SIGNAL_START
1:	system	USER_CALL_SIGNAL_STEP
	jmp	1b

/* %rdi: where to load from. */
user_signals_fault:
	movq	(%rdi), %rsi
	jmp	1b

user_signals_illegal:
	ud2
	jmp	1b

user_signals_handler:
	system	USER_CALL_SIGNAL_HANDLER
	ret

/* Stock's `sigcode`: the frame has the handler first. It calls `sigreturn` again if refused. */
user_signals_code:
	call	*(%rsp)
2:	leaq	16(%rsp), %rdi
	system	USER_CALL_SIGNAL_RETURN
	jmp	2b
user_signals_end:

/*
 * Stock's `sigcode` with its own `sigreturn`, for the call tests (image/CallTest.swift), which
 * have no `execve` to give them one.
 */
	.globl	user_sigcode, user_sigcode_end
	.hidden	user_sigcode, user_sigcode_end
user_sigcode:
	call	*(%rsp)
	leaq	16(%rsp), %rdi
	pushq	$0
	system	417
3:	jmp	3b
user_sigcode_end:
	.section .note.GNU-stack, "", @progbits
