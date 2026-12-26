/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it runs on stock FreeBSD, for which we have no Swift.
 *
 * Signals, with real handlers that the kernel enters.
 */
#include "calls.h"

#define	SIGHUP		1
#define	SIGKILL		9
#define	SIGSEGV		11
#define	SIGSTOP		17
#define	SIGCHLD		20
#define	SIGUSR1		30
#define	SIGUSR2		31
#define	BIT(signal)	(1u << ((signal) - 1))

#define	BLOCK		1
#define	UNBLOCK		2
#define	SETMASK		3

#define	SA_ONSTACK	0x01
#define	SA_RESTART	0x02
#define	SA_NOCLDWAIT	0x20
#define	SA_SIGINFO	0x40

struct alternate {
	void *stack;
	uint64_t size;
	int flags;
};

static uint64_t me, mine;
static volatile int handled;
static int said;
static uint8_t other_stack[16384] __attribute__((aligned(16)));

static void
note(int signal, uint64_t *information, void *context)
{
	const uint32_t *words = (const uint32_t *)information;

	(void)context;
	handled++;
	if (!said)
		return;
	put("handler: signal ");
	put_number(signal);
	put(" signo ");
	put_number(words[0]);
	put(" errno ");
	put_number(words[1]);
	put(" code ");
	put_number(words[2]);
	put(" own ");
	put_number(words[3] == me);
	put(" uid ");
	put_number(words[4]);
	put(" status ");
	put_number(words[5]);
	put(" value ");
	put_number(information[4]);
	put(" mask ");
	put_number(current_mask());
	end_line();
}

static void
actions(void)
{
	static struct action act, old;

	/* What stock's shell did to the signal stays with it, so it is set first. */
	show("sigaction to the default", set_action(SIGUSR1, 0, 0));
	old.handler = note;
	old.flags = 0x77;
	show("sigaction, what USR1 has", call3(SYS_sigaction, SIGUSR1, 0, &old));
	say("handler", (uint64_t)old.handler);
	say("flags", old.flags);
	say("mask", old.mask[0] | old.mask[3]);
	act.handler = note;
	act.flags = SA_SIGINFO | SA_RESTART;
	act.mask[0] = BIT(SIGUSR2) | BIT(SIGKILL) | BIT(SIGSTOP) | BIT(SIGHUP);
	act.mask[2] = 5;
	show("sigaction", call3(SYS_sigaction, SIGUSR1, &act, 0));
	(void)call3(SYS_sigaction, SIGUSR1, 0, &old);
	say("its handler", old.handler == note);
	say("its flags", old.flags);
	say("its mask", old.mask[0]);
	say("the third word of it", old.mask[2]);
	show("sigaction of signal 0", call3(SYS_sigaction, 0, 0, 0));
	show("sigaction of signal 129", call3(SYS_sigaction, 129, &act, 0));
	show("sigaction of SIGKILL", call3(SYS_sigaction, SIGKILL, &act, 0));
	show("sigaction of SIGKILL, only asking", call3(SYS_sigaction, SIGKILL, 0, &old));
	act.flags = 0x80;
	show("sigaction, an unknown flag", call3(SYS_sigaction, SIGUSR1, &act, 0));
	show("sigaction, an action nowhere", call3(SYS_sigaction, SIGUSR1, NOWHERE, 0));
	show("sigaction, a bad signal and an action nowhere", call3(SYS_sigaction, 0, NOWHERE, 0));
	show("sigaction, the old one nowhere", call3(SYS_sigaction, SIGUSR1, 0, NOWHERE));
	(void)set_action(SIGUSR1, note, SA_SIGINFO);
}

static void
masks(void)
{
	static uint32_t set[4], old[4];

	set[0] = BIT(SIGUSR1) | BIT(SIGKILL) | BIT(SIGSTOP);
	show("sigprocmask, block", call3(SYS_sigprocmask, BLOCK, set, old));
	say("the old mask", old[0] | old[1] | old[2] | old[3]);
	say("the mask", current_mask());
	show("sigprocmask, no such way", call3(SYS_sigprocmask, 0, set, 0));
	show("sigprocmask, no such way and no set", call3(SYS_sigprocmask, 0, 0, 0));
	show("sigprocmask, a set nowhere", call3(SYS_sigprocmask, 0, NOWHERE, 0));
	show("sigprocmask, the old one nowhere", call3(SYS_sigprocmask, BLOCK, 0, NOWHERE));
	show("sigpending, nothing", call1(SYS_sigpending, old));
	say("pending", old[0]);
	show("kill itself, blocked", call2(SYS_kill, me, SIGUSR1));
	show("sigpending", call1(SYS_sigpending, old));
	say("pending", old[0]);
	show("sigpending, nowhere", call1(SYS_sigpending, NOWHERE));
	handled = 0;
	said = 1;
	show("unblock", set_mask(UNBLOCK, BIT(SIGUSR1)));
	say("handled", handled);

	show("sigqueue with a value", call3(SYS_sigqueue, me, SIGUSR1, 0x1234));
	show("sigqueue to its thread", call3(SYS_sigqueue, mine, SIGUSR1 | 0x80000000u, 7));
	show("sigqueue to no thread", call3(SYS_sigqueue, 999999, SIGUSR1 | 0x80000000u, 7));
	show("sigqueue of nothing", call3(SYS_sigqueue, me, 0, 0));
	show("sigqueue of signal 129", call3(SYS_sigqueue, me, 129, 0));
	show("sigqueue to process 0", call3(SYS_sigqueue, 0, SIGUSR1, 0));
	show("sigqueue to no process", call3(SYS_sigqueue, 999999, SIGUSR1, 0));
	show("thr_kill", call2(SYS_thr_kill, mine, SIGUSR1));
	show("thr_kill of nothing", call2(SYS_thr_kill, mine, 0));
	show("thr_kill, a bad signal", call2(SYS_thr_kill, mine, 129));
	show("thr_kill of no thread", call2(SYS_thr_kill, 999999, SIGUSR1));
	show("thr_kill of no thread, a bad signal", call2(SYS_thr_kill, 999999, 129));
	show("thr_kill of all others", call2(SYS_thr_kill, -1, SIGUSR1));
	show("thr_kill2", call3(SYS_thr_kill2, me, mine, SIGUSR1));
	show("thr_kill2 of no process", call3(SYS_thr_kill2, 999999, mine, SIGUSR1));
	say("handled", handled);
}

static void
suspending(void)
{
	static uint32_t empty[4];

	(void)set_mask(BLOCK, BIT(SIGUSR1));
	(void)call2(SYS_kill, me, SIGUSR1);
	handled = 0;
	show("sigsuspend with a signal pending", call1(SYS_sigsuspend, empty));
	say("handled", handled);
	say("the mask is back", current_mask());
	show("sigsuspend, nowhere", call1(SYS_sigsuspend, NOWHERE));
	(void)set_mask(UNBLOCK, BIT(SIGUSR1));
}

static void
waiting(void)
{
	static uint32_t set[4];
	static uint64_t information[12], time[2];
	static int number;
	struct result result;

	set[0] = BIT(SIGUSR2);
	(void)set_mask(BLOCK, BIT(SIGUSR2));
	(void)call2(SYS_kill, me, SIGUSR2);
	number = 0;
	show("sigwait", call2(SYS_sigwait, set, &number));
	say("the signal", number);
	show("sigwait, a set nowhere", call2(SYS_sigwait, NOWHERE, &number));
	(void)call2(SYS_kill, me, SIGUSR2);
	show("sigwait, the number nowhere", call2(SYS_sigwait, set, NOWHERE));

	(void)call3(SYS_sigqueue, me, SIGUSR2, 0x99);
	for (int i = 0; i < 12; i++)
		information[i] = 0x1111111111111111ull;
	show("sigwaitinfo", call2(SYS_sigwaitinfo, set, information));
	const uint32_t *words = (const uint32_t *)information;
	say("signo", words[0]);
	say("code", words[2]);
	say("own", words[3] == me);
	say("value", information[4]);
	say("the last word", information[9]);
	say("the word after is left", information[10] == 0x1111111111111111ull);
	(void)call2(SYS_kill, me, SIGUSR2);
	show("sigwaitinfo, the information nowhere", call2(SYS_sigwaitinfo, set, NOWHERE));
	show("sigwaitinfo, a set nowhere", call2(SYS_sigwaitinfo, NOWHERE, information));

	time[0] = time[1] = 0;
	show("sigtimedwait, now", call3(SYS_sigtimedwait, set, 0, time));
	time[1] = 10000000;
	show("sigtimedwait, briefly", call3(SYS_sigtimedwait, set, 0, time));
	time[1] = 1000000000;
	show("sigtimedwait, a time that is none", call3(SYS_sigtimedwait, set, 0, time));
	(void)call2(SYS_kill, me, SIGUSR2);
	show("the same with a signal pending", call3(SYS_sigtimedwait, set, 0, time));
	show("sigtimedwait, a time nowhere", call3(SYS_sigtimedwait, NOWHERE, 0, NOWHERE));
	show("sigtimedwait, a set nowhere", call3(SYS_sigtimedwait, NOWHERE, 0, 0));

	/* Another signal, with a handler, ends the wait, restart or not. */
	(void)set_action(SIGUSR1, note, SA_SIGINFO | SA_RESTART);
	struct result child = call0(SYS_fork);
	if (!child.failed && child.value == 0) {
		pause_milliseconds(200);
		(void)call2(SYS_kill, me, SIGUSR1);
		(void)call1(SYS_exit, 0);
	}
	time[0] = 10;
	time[1] = 0;
	said = 0;
	handled = 0;
	result = call3(SYS_sigtimedwait, set, 0, time);
	show("sigtimedwait that a handled signal ends", result);
	say("handled", handled);
	(void)call3(SYS_wait4, child.value, &number, 0);
	said = 1;
	(void)set_mask(UNBLOCK, BIT(SIGUSR2));
}

/* A `wait4` that a handled signal interrupts: it begins again with `SA_RESTART`. */
static void
restarting(const char *what, int flags)
{
	static int status;

	(void)set_action(SIGUSR1, note, flags);
	struct result child = call0(SYS_fork);
	if (!child.failed && child.value == 0) {
		pause_milliseconds(200);
		(void)call2(SYS_kill, me, SIGUSR1);
		pause_milliseconds(400);
		(void)call1(SYS_exit, 0);
	}
	handled = 0;
	said = 0;
	struct result result = call3(SYS_wait4, child.value, &status, 0);
	said = 1;
	put(what);
	if (result.failed)
		show("", result);
	else {
		put(" finds the child");
		end_line();
	}
	say("handled", handled);
	if (result.failed)
		(void)call3(SYS_wait4, child.value, &status, 0);
}

static void
children(void)
{
	static int status;

	(void)set_action(SIGCHLD, note, SA_SIGINFO);
	(void)set_mask(BLOCK, BIT(SIGCHLD));
	struct result child = call0(SYS_fork);
	if (!child.failed && child.value == 0)
		(void)call1(SYS_exit, 4);
	static uint32_t empty[4];
	show("sigsuspend until the child has ended", call1(SYS_sigsuspend, empty));
	(void)set_mask(UNBLOCK, BIT(SIGCHLD));
	(void)call3(SYS_wait4, child.value, &status, 0);

	(void)set_action(SIGCHLD, 0, SA_NOCLDWAIT);
	child = call0(SYS_fork);
	if (!child.failed && child.value == 0)
		(void)call1(SYS_exit, 0);
	show("wait4 with SA_NOCLDWAIT", call3(SYS_wait4, child.value, &status, 0));
	(void)set_action(SIGCHLD, 0, 0);
}

/* A forked child has its parent's handlers, and returns from them. */
static int
handled_in_child(void)
{
	(void)set_action(SIGUSR1, note, SA_SIGINFO);
	handled = 0;
	said = 0;
	(void)call2(SYS_kill, call0(SYS_getpid).value, SIGUSR1);
	said = 1;
	say("handled in the child", handled);
	return (0);
}

static void
on_stack(int signal, uint64_t *information, void *context)
{
	static struct alternate now, other = { other_stack, sizeof(other_stack), 0 };
	uint8_t here = 0;

	(void)signal;
	(void)information;
	(void)context;
	handled++;
	say("the handler is on the other stack",
	    &here >= other_stack && &here < other_stack + sizeof(other_stack));
	show("sigaltstack in the handler", call2(SYS_sigaltstack, 0, &now));
	say("its flags", now.flags);
	show("a change there", call2(SYS_sigaltstack, &other, 0));
}

static void
stacks(void)
{
	static struct alternate new, old;

	old.flags = 99;
	show("sigaltstack, asking", call2(SYS_sigaltstack, 0, &old));
	say("flags", old.flags);
	say("size", old.size);
	new = (struct alternate){ other_stack, sizeof(other_stack), 8 };
	show("sigaltstack, unknown flags", call2(SYS_sigaltstack, &new, 0));
	new = (struct alternate){ other_stack, 64, 0 };
	show("sigaltstack, too small", call2(SYS_sigaltstack, &new, 0));
	show("sigaltstack, nowhere", call2(SYS_sigaltstack, NOWHERE, 0));
	new = (struct alternate){ other_stack, sizeof(other_stack), 0 };
	show("sigaltstack", call2(SYS_sigaltstack, &new, &old));
	say("the old flags", old.flags);
	(void)call2(SYS_sigaltstack, 0, &old);
	say("the stack", old.stack == other_stack);
	say("the size", old.size);
	say("flags", old.flags);
	(void)set_action(SIGUSR1, on_stack, SA_ONSTACK);
	handled = 0;
	(void)call2(SYS_kill, me, SIGUSR1);
	say("handled", handled);
	new = (struct alternate){ 0, 0, 4 };
	show("sigaltstack off", call2(SYS_sigaltstack, &new, 0));
}

static void
blocking_word(void)
{
	static uint32_t word[2];

	show("sigfastblock, no such command", call2(SYS_sigfastblock, 0, word));
	show("sigfastblock, unblock without a word", call2(SYS_sigfastblock, 2, 0));
	show("sigfastblock, unset without a word", call2(SYS_sigfastblock, 3, 0));
	show("sigfastblock, not aligned", call2(SYS_sigfastblock, 1, (char *)word + 1));
	show("sigfastblock, set", call2(SYS_sigfastblock, 1, word));
	show("sigfastblock, set again", call2(SYS_sigfastblock, 1, word));
	show("sigfastblock, unset", call2(SYS_sigfastblock, 3, 0));
}

void
test_signals(void)
{
	static uint64_t number;

	me = call0(SYS_getpid).value;
	(void)call1(SYS_thr_self, &number);
	mine = number;
	actions();
	masks();
	suspending();
	waiting();
	said = 1;
	restarting("wait4 with SA_RESTART", SA_RESTART);
	restarting("wait4 without it", 0);
	children();
	in_child("a handler in a child", handled_in_child);
	stacks();
	blocking_word();
	show("sigreturn, nowhere", call1(SYS_sigreturn, NOWHERE));
	(void)set_action(SIGUSR1, 0, 0);
	(void)set_mask(SETMASK, 0);
}
