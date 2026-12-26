/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it runs on stock FreeBSD, for which we have no Swift.
 *
 * `execve` and `fexecve`: what they refuse, and the modes in which image/ExecveTest.swift
 * has this program replace itself.
 */
#include "calls.h"

/* Longer than `ARG_MAX`, 512 KiB, and `PATH_MAX`. */
static char much[600 * 1024];

void
test_execve(void)
{
	char *nothing[] = { NULL };
	char *arguments[] = { "program", NULL };
	char *wrong[] = { "program", (char *)NOWHERE, NULL };
	char *huge[] = { "program", much, NULL };

	for (size_t at = 0; at + 1 < sizeof(much); at++)
		much[at] = 'a';

	show("execve of a path that is nowhere", call3(SYS_execve, NOWHERE, arguments, nothing));
	show("execve of no file", call3(SYS_execve, "no-such-file", arguments, nothing));
	show("execve of an empty path", call3(SYS_execve, "", arguments, nothing));
	show("execve of a directory", call3(SYS_execve, ".", arguments, nothing));
	show("execve of a file that may not be run", call3(SYS_execve, "in", arguments, nothing));
	show("execve through a file", call3(SYS_execve, "in/x", arguments, nothing));
	show("execve without a vector", call3(SYS_execve, "in", NULL, nothing));
	show("execve without arguments", call3(SYS_execve, "no-such-file", nothing, nothing));
	show("execve of an argument that is nowhere", call3(SYS_execve, "in", wrong, nothing));
	show("execve of an environment that is nowhere", call3(SYS_execve, "in", arguments, NOWHERE));
	show("execve of too many bytes", call3(SYS_execve, "in", huge, nothing));
	much[1100] = '\0';
	show("execve of a path that is too long", call3(SYS_execve, much, arguments, nothing));
	much[1100] = 'a';

	show("fexecve of no descriptor", call3(SYS_fexecve, 99, arguments, nothing));
	show("fexecve of a file open for writing", call3(SYS_fexecve, 1, arguments, nothing));
	show("fexecve of a file that may not be run", call3(SYS_fexecve, 3, arguments, nothing));
	show("fexecve of a pipe", call3(SYS_fexecve, 8, arguments, nothing));
}

/* MARK: The modes of image/ExecveTest.swift */

static int
is(const char *a, const char *b)
{
	while (*a != '\0' && *a == *b)
		a++, b++;
	return (*a == *b);
}

__attribute__((noreturn)) static void
leave(int status)
{
	for (;;)
		(void)call1(SYS_exit, status);
}

/* Runs this program again, which its arguments say what to do. */
static void
again(const char *mode, const char *count)
{
	char *arguments[] = { "/calls", (char *)mode, (char *)count, NULL };
	char *environment[] = { "A=1", NULL };

	(void)call3(SYS_execve, "/calls", arguments, environment);
}

/* Returns when `mode` is not one of these. `words` is as `start` has it. */
void
mode_execve(const uint64_t *words)
{
	const char *mode = (const char *)words[2];
	const char *count = words[0] > 2 ? (const char *)words[3] : NULL;
	const char *first = (const char *)words[words[0] + 2];
	char digits[2] = { 0, 0 };
	char byte;

	if (is(mode, "quit"))
		leave(5);
	if (is(mode, "read")) {
		(void)call3(SYS_read, 8, &byte, 1);
		leave(6);
	}
	if (is(mode, "wait")) {
		again("read", NULL);
		leave(9);
	}
	if (is(mode, "exec")) {
		again("done", NULL);
		leave(9);
	}
	/* By `exec`, whose process has its descriptor 7 marked close-on-exec and not its 8. */
	if (is(mode, "done"))
		leave(first != NULL && is(first, "A=1") && call2(SYS_dup2, 7, 7).failed &&
		    !call2(SYS_dup2, 8, 8).failed ? 7 : 8);
	/* As many more times as the digit says. */
	if (is(mode, "chain") && count != NULL) {
		if (*count == '0')
			leave(first != NULL && is(first, "A=1") ? 7 : 8);
		digits[0] = *count - 1;
		again("chain", digits);
		leave(9);
	}
}
