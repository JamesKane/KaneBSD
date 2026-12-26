/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it runs on stock FreeBSD, for which we have no Swift.
 *
 * Capability mode, which there is no way out of.
 */
#include "calls.h"

void
test_capability_mode(void)
{
	static uint32_t mode = 7;

	show("cap_getmode", call1(SYS_cap_getmode, &mode));
	say("the mode", mode);
	show("cap_getmode, nowhere", call1(SYS_cap_getmode, NOWHERE));
	show("cap_enter", call0(SYS_cap_enter));
	show("cap_getmode", call1(SYS_cap_getmode, &mode));
	say("the mode", mode);
	show("cap_enter again", call0(SYS_cap_enter));

	show_success("getpid", call0(SYS_getpid));
	show("getuid", call0(SYS_getuid));
	show_success("getppid", call0(SYS_getppid));
	show("umask(022)", call1(SYS_umask, 022));
	show("dup2(3, 50)", call2(SYS_dup2, 3, 50));
	show("close(50)", call1(SYS_close, 50));
	show("write(9, 2)", call3(SYS_write, 9, "hi", 2));
	show("sched_yield", call0(SYS_sched_yield));
	show("open", call3(SYS_open, "x", 0, 0));
	show("syscall(open)", call3(SYS_syscall, SYS_open, "x", 0));
	show("number 0 by syscall", call1(SYS_syscall, SYS_syscall));
	show("number 11, which is obsolete", call0(11));
	show("number 608", call0(SYS_MAXSYSCALL));
	show("number 5000", call0(5000));
	show("seven words", call0(SYS_afs3_syscall));
#ifdef __x86_64__
	/* The words are fetched before the mode is looked at. */
	show("seven words on no stack", call_on_stack(SYS_afs3_syscall, (uint64_t)NOWHERE));
#endif
}
