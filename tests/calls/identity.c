/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it runs on stock FreeBSD, for which we have no Swift.
 *
 * Who the caller is, and the numbers of calls.
 */
#include "calls.h"

void
test_identity(void)
{
	struct result pid = call0(SYS_getpid);
	uint64_t id;

	say("getpid above 1", !pid.failed && pid.value > 1);
	say("getpid's second result", pid.second);
	say("getppid above 0", call0(SYS_getppid).value > 0);
	show("getuid", call0(SYS_getuid));
	show("geteuid", call0(SYS_geteuid));
	show("getgid", call0(SYS_getgid));
	show("getegid", call0(SYS_getegid));
	show("issetugid", call0(SYS_issetugid));

	/* The number is 32 bits, and `syscall` and `__syscall` take it as an argument. */
	say("getpid with high bits", call0(0x100000000ull | SYS_getpid).value == pid.value);
	say("syscall(getpid)", call1(SYS_syscall, SYS_getpid).value == pid.value);
	say("__syscall(getpid)", call1(SYS___syscall, SYS_getpid).value == pid.value);
	say("syscall with high bits", call1(SYS_syscall, 0x500000000ull | SYS_getpid).value == pid.value);
	show("syscall(close, -1)", call2(SYS_syscall, SYS_close, -1));

	id = 0;
	show("thr_self", call1(SYS_thr_self, &id));
	say("a thread's id above 0", id > 0);
	{
		static char bytes[24];

		show("thr_self, unaligned", call1(SYS_thr_self, bytes + 1));
		say("the id's first byte", (unsigned char)bytes[1] == (unsigned char)id);
	}
	show("thr_self, nowhere", call1(SYS_thr_self, NOWHERE));
	show("thr_self, null", call1(SYS_thr_self, 0));
	show("thr_self, the kernel's", call1(SYS_thr_self, KERNELS));
	show("sched_yield", call0(SYS_sched_yield));
}
