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
	mov	x8, #\number
	svc	#0
	.endm

	.section .rodata.user_signals, "a", %progbits
	.globl	user_signals, user_signals_handler, user_signals_code, user_signals_fault
	.globl	user_signals_illegal, user_signals_end
	.hidden	user_signals, user_signals_handler, user_signals_code, user_signals_fault
	.hidden	user_signals_illegal, user_signals_end
	.balign	4
user_signals:
	call	USER_CALL_SIGNAL_START
1:	call	USER_CALL_SIGNAL_STEP
	b	1b

/* x0: where to load from. */
user_signals_fault:
	ldr	x1, [x0]
	b	1b

user_signals_illegal:
	udf	#0
	b	1b

user_signals_handler:
	call	USER_CALL_SIGNAL_HANDLER
	ret

/* Stock's `sigcode`: x8 has the handler. It calls `sigreturn` again if refused. */
user_signals_code:
	blr	x8
2:	add	x0, sp, #80
	call	USER_CALL_SIGNAL_RETURN
	b	2b
user_signals_end:

/*
 * Stock's `sigcode` with its own `sigreturn`, for the call tests (image/CallTest.swift), which
 * have no `execve` to give them one.
 */
	.globl	user_sigcode, user_sigcode_end
	.hidden	user_sigcode, user_sigcode_end
user_sigcode:
	blr	x8
	add	x0, sp, #80
	mov	x8, #417
	svc	#0
3:	b	3b
user_sigcode_end:
	.section .note.GNU-stack, "", %progbits
