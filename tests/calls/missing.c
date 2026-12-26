/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it runs on stock FreeBSD, for which we have no Swift.
 *
 * Numbers that name no call. SIGSYS is ignored.
 */
#include "calls.h"

void
test_missing(void)
{
	static uint64_t stack[8];

	show("number 0 by syscall", call1(SYS_syscall, SYS_syscall));
	show("number 198 by syscall", call1(SYS_syscall, SYS___syscall));
	show("number 11, which is obsolete", call0(11));
	show("number 608", call0(SYS_MAXSYSCALL));
	show("number 5000", call0(5000));
	show("number -1", call0(-1));
	/* afs3_syscall has seven words. No module has it. */
	show("seven words", call0(SYS_afs3_syscall));
#ifdef __x86_64__
	show("seven words on a stack", call_on_stack(SYS_afs3_syscall, (uint64_t)stack));
	show("seven words on no stack", call_on_stack(SYS_afs3_syscall, (uint64_t)NOWHERE));
#else
	(void)stack;
#endif
}
