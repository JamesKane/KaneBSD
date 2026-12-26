/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because the kernel says what is in every register. The program of the signal
 * tests (image/SignalDeliveryTest.swift). The kernel sets its
 * registers and looks at them, so it only has to call, to take a handler's `ret`, and to
 * be the code that a handler returns to. It is copied into a program's page.
 */
#include "user.h"

	.macro	call number
	li	t0, \number
	ecall
	.endm

	.section .rodata.user_signals, "a", @progbits
	.option	push
	.option	norelax
	.globl	user_signals, user_signals_handler, user_signals_code, user_signals_fault
	.globl	user_signals_illegal, user_signals_end
	.hidden	user_signals, user_signals_handler, user_signals_code, user_signals_fault
	.hidden	user_signals_illegal, user_signals_end
	.balign	4
user_signals:
	call	USER_CALL_SIGNAL_START
1:	call	USER_CALL_SIGNAL_STEP
	j	1b

/* a0: where to load from. */
user_signals_fault:
	ld	a1, 0(a0)
	j	1b

user_signals_illegal:
	.4byte	0
	j	1b

/* The handler is entered directly, with `ra` in the signal's code. */
user_signals_handler:
	call	USER_CALL_SIGNAL_HANDLER
	ret

/* Stock's `sigcode`. It calls `sigreturn` again if refused. */
user_signals_code:
2:	addi	a0, sp, 80
	call	USER_CALL_SIGNAL_RETURN
	j	2b
user_signals_end:

/*
 * Stock's `sigcode` with its own `sigreturn`, for the call tests (image/CallTest.swift), which
 * have no `execve` to give them one.
 */
	.globl	user_sigcode, user_sigcode_end
	.hidden	user_sigcode, user_sigcode_end
user_sigcode:
	addi	a0, sp, 80
	li	t0, 417
	ecall
3:	j	3b
user_sigcode_end:
	.option	pop
	.section .note.GNU-stack, "", @progbits
