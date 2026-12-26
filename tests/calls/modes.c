/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it runs on stock FreeBSD, for which we have no Swift.
 *
 * What needs someone beside the program: our kernel's test posts signals and writes into the
 * pipe on 8 and 9 while these run. Until `sigaction` and threads are built, stock has no
 * part in them.
 */
#include "calls.h"

static char buffer[8];

/* A signal whose action restarts, then data from a second thread: one read. Then one that
 * does not: `EINTR`. */
void
mode_waits(void)
{
	static uint64_t threads;

	if (__atomic_fetch_add(&threads, 1, __ATOMIC_SEQ_CST) == 0) {
		show("a read that begins again", call3(SYS_read, 8, buffer, 1));
		show("a read that is interrupted", call3(SYS_read, 8, buffer, 1));
	} else {
		(void)call3(SYS_write, 9, "x", 1);
		(void)call1(SYS_thr_exit, 0);
	}
}

/* A second thread enters capability mode while the first one reads. */
void
mode_beside(void)
{
	static uint32_t mode;
	static uint64_t threads;

	if (__atomic_fetch_add(&threads, 1, __ATOMIC_SEQ_CST) == 0) {
		show("a read beside another thread", call3(SYS_read, 8, buffer, 1));
		show("cap_getmode", call1(SYS_cap_getmode, &mode));
		say("the mode", mode);
	} else {
		show("cap_enter beside a read", call0(SYS_cap_enter));
		(void)call3(SYS_write, 9, "y", 1);
		(void)call1(SYS_thr_exit, 0);
		put("thr_exit returned");
		end_line();
	}
}
