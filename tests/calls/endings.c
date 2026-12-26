/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it runs on stock FreeBSD, for which we have no Swift.
 *
 * `thr_exit`. `_exit` is what ends the program.
 */
#include "calls.h"

void
test_endings(void)
{
	static uint64_t state;

	/* The last thread stays: the call returns. */
	show("thr_exit of the only thread", call1(SYS_thr_exit, &state));
	say("its word", state);
	show("thr_exit of the only thread, nowhere", call1(SYS_thr_exit, NOWHERE));
}
