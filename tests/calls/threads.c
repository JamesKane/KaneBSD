/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it runs on stock FreeBSD, for which we have no Swift.
 *
 * Threads of one process, their suspending and waking, and the plain wait and wake of
 * `_umtx_op`.
 */
#include "calls.h"

#define	WAKE		3
#define	WAIT		2
#define	WAIT_UINT	11
#define	WAIT_PRIVATE	15
#define	WAKE_PRIVATE	16
#define	NWAKE_PRIVATE	21

#define	umtx(object, operation, value, size, time) \
	call6(SYS__umtx_op, (uint64_t)(object), (operation), (value), (uint64_t)(size), (uint64_t)(time), 0)

struct parameters {
	void (*start)(void *);
	void *argument;
	void *stack;
	uint64_t stack_size;
	void *tls;
	uint64_t tls_size;
	long *child_number, *parent_number;
	int flags, padding;
	void *priority;
	void *spare[3];
};

static uint8_t stacks[2][16384] __attribute__((aligned(16)));
static volatile uint32_t word, ready;
static volatile uint64_t seen_argument, seen_number;
static long state[2];
static struct result woken;

static void
worker(void *argument)
{
	static long number;

	(void)call1(SYS_thr_self, &number);
	seen_argument = (uint64_t)argument;
	seen_number = number;
	word = 1;
	(void)umtx(&word, WAKE_PRIVATE, 1, 0, 0);
	for (;;)
		(void)call1(SYS_thr_exit, &state[0]);
}

static void
suspended(void *argument)
{
	(void)argument;
	ready = 1;
	(void)umtx(&ready, WAKE_PRIVATE, 1, 0, 0);
	woken = call1(SYS_thr_suspend, 0);
	for (;;)
		(void)call1(SYS_thr_exit, &state[1]);
}

static struct parameters
parameters(void (*start)(void *), int which)
{
	static long child, parent;

	return ((struct parameters){ start, (void *)0xabcd, stacks[which], sizeof(stacks[which]), 0, 0,
	    &child, &parent, 0, 0, 0, { 0, 0, 0 } });
}

static void
wait_for(const volatile uint32_t *at, uint32_t while_it_is)
{
	while (*at == while_it_is)
		(void)umtx(at, WAIT_PRIVATE, while_it_is, 0, 0);
}

static void
wait_for_end(long *at)
{
	while (*(volatile long *)at == 0)
		(void)umtx(at, WAIT, 0, 0, 0);
}

static void
making(void)
{
	static struct parameters new;
	static long own;

	(void)call1(SYS_thr_self, &own);
	new = parameters(worker, 0);
	show("thr_new", call2(SYS_thr_new, &new, sizeof(new)));
	wait_for(&word, 0);
	wait_for_end(&state[0]);
	say("its argument", seen_argument);
	say("its number is written for both",
	    (uint64_t)*new.child_number == seen_number && (uint64_t)*new.parent_number == seen_number);
	say("and is another's", seen_number != (uint64_t)own);
	say("its end is stored", state[0]);

	show("thr_new, too long", call2(SYS_thr_new, &new, sizeof(new) + 1));
	show("thr_new, a negative size", call2(SYS_thr_new, &new, -1));
	show("thr_new, nowhere", call2(SYS_thr_new, NOWHERE, sizeof(new)));
	new.flags = 8;
	show("thr_new, an unknown flag", call2(SYS_thr_new, &new, sizeof(new)));
	new.flags = 0;
	new.child_number = NOWHERE;
	show("thr_new, the number nowhere", call2(SYS_thr_new, &new, sizeof(new)));
	new = parameters(worker, 0);
	new.priority = NOWHERE;
	show("thr_new, a priority nowhere", call2(SYS_thr_new, &new, sizeof(new)));
}

static void
suspension(void)
{
	static struct parameters new;
	static long own;
	static uint64_t time[2];

	(void)call1(SYS_thr_self, &own);
	show("thr_wake of itself", call1(SYS_thr_wake, own));
	show("thr_suspend after it", call1(SYS_thr_suspend, 0));
	show("thr_suspend for no time", call1(SYS_thr_suspend, time));
	time[1] = 10000000;
	show("thr_suspend briefly", call1(SYS_thr_suspend, time));
	time[1] = 1000000000;
	show("thr_suspend, a time that is none", call1(SYS_thr_suspend, time));
	show("thr_suspend, nowhere", call1(SYS_thr_suspend, NOWHERE));
	show("thr_wake of nobody", call1(SYS_thr_wake, 999999));

	new = parameters(suspended, 1);
	(void)call2(SYS_thr_new, &new, sizeof(new));
	wait_for(&ready, 0);
	pause_milliseconds(100);
	show("thr_wake of a thread", call1(SYS_thr_wake, *new.child_number));
	wait_for_end(&state[1]);
	show("thr_suspend until woken", woken);

	show("thr_set_name", call2(SYS_thr_set_name, own, "tester"));
	show("thr_set_name, a long one",
	    call2(SYS_thr_set_name, own, "a name that is far too long for any thread"));
	show("thr_set_name of nobody", call2(SYS_thr_set_name, 999999, "x"));
	show("thr_set_name, nowhere", call2(SYS_thr_set_name, own, NOWHERE));
	show("thr_set_name of nobody, nowhere", call2(SYS_thr_set_name, 999999, NOWHERE));
}

static void
waits(void)
{
	static uint32_t number = 5;
	static uint64_t wide = 0x500000005ull, time[2] = { 0, 10000000 }, bad[2] = { 0, 1000000000 };
	static void *list[1] = { &number };

	show("wait on another value", umtx(&number, WAIT_PRIVATE, 6, 0, 0));
	show("wait on a value, briefly", umtx(&number, WAIT_PRIVATE, 5, 16, time));
	show("shared wait, briefly", umtx(&number, WAIT_UINT, 5, 16, time));
	show("wait on a long, another value", umtx(&wide, WAIT, 5, 0, 0));
	show("wait on a long, briefly", umtx(&wide, WAIT, 0x500000005ull, 16, time));
	show("wait, a time that is none", umtx(&number, WAIT_PRIVATE, 5, 16, bad));
	show("wait, a time nowhere", umtx(&number, WAIT_PRIVATE, 5, 16, NOWHERE));
	show("wait on nothing", umtx(NOWHERE, WAIT_PRIVATE, 5, 0, 0));
	show("wake with nobody", umtx(&number, WAKE_PRIVATE, 1, 0, 0));
	show("shared wake with nobody", umtx(&number, WAKE, 1, 0, 0));
	show("shared wake of nothing", umtx(NOWHERE, WAKE, 1, 0, 0));
	show("wake of many", umtx(list, NWAKE_PRIVATE, 1, 0, 0));
	show("wake of many, nowhere", umtx(NOWHERE, NWAKE_PRIVATE, 1, 0, 0));
	show("no such operation", umtx(&number, 999, 0, 0, 0));
}

/* One word of memory that two processes share: the wait of one is woken by the other. */
static void
between_processes(void)
{
	static int status;
	struct result memory = call6(SYS_mmap, 0, 4096, 3, 0x1001, (uint64_t)-1, 0);
	volatile uint32_t *shared = (volatile uint32_t *)memory.value;

	if (memory.failed) {
		show("shared memory", memory);
		return;
	}
	struct result child = call0(SYS_fork);
	if (!child.failed && child.value == 0) {
		pause_milliseconds(100);
		*shared = 1;
		(void)umtx(shared, WAKE, 1, 0, 0);
		(void)call1(SYS_exit, 0);
	}
	while (*shared == 0)
		(void)umtx(shared, WAIT_UINT, 0, 0, 0);
	say("woken by the child", *shared);
	(void)call3(SYS_wait4, child.value, &status, 0);
	(void)call2(SYS_munmap, shared, 4096);
}

void
test_threads(void)
{
	making();
	suspension();
	waits();
	between_processes();
}
