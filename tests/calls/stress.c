/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it is part of the program that stock runs, for which we have no Swift.
 *
 * The stress test of processes, signals, threads and maps (image/CallTest.swift): processes
 * on every CPU that fork, wait, signal and map at once. Stock does not run it. It writes one
 * line, so that the kernel can see that nothing went wrong.
 */
#include "calls.h"

#define	ROUNDS		40
#define	WORKERS		4
#define	THREADS		2

#define	PAGE		4096
#define	READ		1
#define	WRITE		2
#define	SHARED		0x1
#define	PRIVATE		0x2
#define	ANON		0x1000
#define	SIGSEGV		11
#define	SIGUSR1		30
#define	SIGUSR2		31
#define	SA_RESTART	0x02
#define	SA_SIGINFO	0x40
#define	WAKE		3
#define	WAIT_UINT	11

#define	umtx(object, operation, value) \
	call6(SYS__umtx_op, (uint64_t)(object), (operation), (value), 0, 0, 0)

struct parameters {
	void (*start)(void *);
	void *argument, *stack;
	uint64_t stack_size;
	void *tls;
	uint64_t tls_size;
	long *child_number, *parent_number;
	int flags, padding;
	void *priority, *spare[3];
};

static uint8_t stacks[THREADS][16384] __attribute__((aligned(16)));
static long ended[THREADS];
static volatile int taken, faults;
static uint8_t *volatile faulting;
static uint64_t main_thread;

/* Leaves the process with the line that failed, which its parent reports. */
#define	check(condition)	do { if (!(condition)) leave(__LINE__); } while (0)

static void
leave(int code)
{
	for (;;)
		(void)call1(SYS_exit, code > 255 ? code - 255 : code);
}

static void
count(int signal, uint64_t *information, void *context)
{
	(void)signal;
	(void)information;
	(void)context;
	taken++;
}

static void
mend(int signal, uint64_t *information, void *context)
{
	(void)signal;
	(void)information;
	(void)context;
	faults++;
	check(call3(SYS_mprotect, faulting, PAGE, READ | WRITE).failed == 0);
}

static uint8_t *
map(uint64_t length, int flags, int fd)
{
	struct result result = call6(SYS_mmap, 0, length, fd < 0 ? READ | WRITE : READ, flags,
	    (uint64_t)(int64_t)fd, 0);

	check(!result.failed);
	return ((uint8_t *)result.value);
}

/* A thread maps and unmaps while its process forks, and signals the first thread. */
static void
churn(void *argument)
{
	long *at = argument;

	for (int i = 0; i < 8; i++) {
		uint8_t *pages = map(3 * PAGE, PRIVATE | ANON, -1);

		pages[PAGE] = (uint8_t)i;
		check(pages[PAGE] == (uint8_t)i);
		check(!call2(SYS_munmap, pages, 3 * PAGE).failed);
		check(!call2(SYS_thr_kill, main_thread, SIGUSR2).failed);
		(void)call0(SYS_sched_yield);
	}
	for (;;)
		(void)call1(SYS_thr_exit, at);
}

static void
threads(void)
{
	static struct parameters new;
	static long number;

	for (int i = 0; i < THREADS; i++) {
		ended[i] = 0;
		new = (struct parameters){ churn, &ended[i], stacks[i], sizeof(stacks[i]), 0, 0,
		    &number, &number, 0, 0, 0, { 0, 0, 0 } };
		check(!call2(SYS_thr_new, &new, sizeof(new)).failed);
	}
}

static void
join(void)
{
	for (int i = 0; i < THREADS; i++)
		while (*(volatile long *)&ended[i] == 0)
			(void)umtx(&ended[i], 2 /* WAIT */, 0);
}

/* A worker: threads, a fork beside them, private and shared memory, a fault, and a file. */
static void
worker(int which, int round, volatile uint32_t *shared)
{
	static int status;
	uint8_t *private = map(4 * PAGE, PRIVATE | ANON, -1);
	uint8_t *both = map(PAGE, SHARED | ANON, -1);
	uint64_t me = call0(SYS_getpid).value;
	static uint64_t number;

	check(!call1(SYS_thr_self, &number).failed);
	main_thread = number;
	for (int i = 0; i < 4; i++)
		private[i * PAGE] = (uint8_t)(which + i);
	threads();
	taken = 0;
	struct result child = call0(SYS_fork);
	check(!child.failed);
	if (child.value == 0) {
		for (int i = 0; i < 4; i++) {
			check(private[i * PAGE] == (uint8_t)(which + i));
			private[i * PAGE] = 0xee;
		}
		both[0] = (uint8_t)(which + 1);
		check(!call2(SYS_kill, me, SIGUSR1).failed);
		check(!call2(SYS_munmap, private, PAGE).failed);
		leave(which + 1);
	}
	struct result found = call3(SYS_wait4, child.value, &status, 0);
	check(!found.failed && found.value == child.value);
	check(status == (which + 1) << 8);
	join();
	check(taken >= 1);
	for (int i = 0; i < 4; i++)
		check(private[i * PAGE] == (uint8_t)(which + i));
	check(both[0] == which + 1);

	faults = 0;
	faulting = private + PAGE;
	check(!call3(SYS_mprotect, faulting, PAGE, READ).failed);
	faulting[1] = 1;
	check(faults == 1 && faulting[1] == 1);

	uint8_t *file = map(PAGE, round & 1 ? SHARED : PRIVATE, 3);
	check(file[1] == '1');
	if (round & 2)
		check(!call2(SYS_munmap, file, PAGE).failed);
	if (round & 1)
		check(!call3(SYS_madvise, private, 4 * PAGE, 5 /* MADV_FREE */).failed);
	/* Says that it is here, and waits for its parent's word. */
	shared[which] = 1;
	(void)umtx(&shared[which], WAKE, 1);
	while (shared[WORKERS] == 0)
		(void)umtx(&shared[WORKERS], WAIT_UINT, 0);
	/* Its maps and threads go with it. */
	leave(0);
}

void
mode_stress(void)
{
	static int status;
	volatile uint32_t *shared = (volatile uint32_t *)map(PAGE, SHARED | ANON, -1);
	int wrong = 0;


	(void)set_action(SIGUSR1, count, SA_SIGINFO | SA_RESTART);
	(void)set_action(SIGUSR2, count, SA_SIGINFO | SA_RESTART);
	(void)set_action(SIGSEGV, mend, SA_SIGINFO);
	for (int round = 0; round < ROUNDS && !wrong; round++) {
		static uint64_t children[WORKERS];

		for (int i = 0; i <= WORKERS; i++)
			shared[i] = 0;
		for (int which = 0; which < WORKERS; which++) {
			struct result child = call0(SYS_fork);

			if (!child.failed && child.value == 0)
				worker(which, round, shared);
			if (child.failed)
				wrong = __LINE__;
			children[which] = child.value;
		}
		for (int which = 0; which < WORKERS && !wrong; which++) {
			(void)call2(SYS_kill, children[which], SIGUSR1);
			/* One that ended early has not said that it is here. */
			while (shared[which] == 0) {
				struct result found = call3(SYS_wait4, children[which], &status, 1 /* WNOHANG */);

				if (!found.failed && found.value == children[which]) {
					wrong = status;
					children[which] = 0;
					break;
				}
				(void)call0(SYS_sched_yield);
			}
		}
		shared[WORKERS] = 1;
		(void)umtx(&shared[WORKERS], WAKE, WORKERS);
		for (int which = 0; which < WORKERS; which++) {
			if (children[which] == 0)
				continue;
			struct result found = call3(SYS_wait4, children[which], &status, 0);

			if (found.failed || status != 0)
				wrong = found.failed ? __LINE__ : status;
		}
		if (call3(SYS_wait4, -1, &status, 0).failed == 0)
			wrong = __LINE__;
	}
	if (wrong)
		say("stress: wrong", (uint64_t)wrong);
	else {
		put("stress is well");
		end_line();
	}
}
