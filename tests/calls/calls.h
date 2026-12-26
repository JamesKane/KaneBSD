/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it runs on stock FreeBSD, for which we have no Swift.
 *
 * What the call tests are written with (docs/lld/syscall-path.md, Call tests). There is no
 * library under them: a libc would make calls of its own before `main`, which we could not
 * build one at a time.
 */
#pragma once
#include <stddef.h>
#include <stdint.h>

/* A call's numbers and constants, as FreeBSD's headers have them. */
#include <sys/syscall.h>

/* What the kernel left: the error flag, the first result or the errno, and the second. */
struct result {
	uint64_t failed, value, second;
};

struct result call6(uint64_t number, uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e,
    uint64_t f);
#ifdef __x86_64__
/* With `stack` as the stack pointer, where amd64 has the words after the sixth. */
struct result call_on_stack(uint64_t number, uint64_t stack);
#endif

/*
 * The third argument's register is the second result's on amd64, which a call with one result
 * leaves as it was. So calls with fewer than three arguments pass this there.
 */
#define	KEPT	0x5eed

#define	call0(n)		call6(n, 0, 0, KEPT, 0, 0, 0)
#define	call1(n, a)		call6(n, (uint64_t)(a), 0, KEPT, 0, 0, 0)
#define	call2(n, a, b)		call6(n, (uint64_t)(a), (uint64_t)(b), KEPT, 0, 0, 0)
#define	call3(n, a, b, c)	call6(n, (uint64_t)(a), (uint64_t)(b), (uint64_t)(c), 0, 0, 0)

/* An address that nothing is at, and one of the kernel's. */
#define	NOWHERE		((void *)0x10)
#define	KERNELS		((void *)0xffffffc000000000ull)

/* One line of the transcript. Text and numbers, then `end_line`. */
void put(const char *text);
void put_number(uint64_t number);
void end_line(void);

/* "<what> = <value> <second>", or "<what>: errno <n>". */
void show(const char *what, struct result result);
/* The same for a value that differs from run to run: only whether it succeeded. */
void show_success(const char *what, struct result result);
/* "<what> is <value>". */
void say(const char *what, uint64_t value);

/*
 * Forks. The child runs `body` and exits with what it returns; the parent waits and writes
 * "<what> ends with <status>".
 */
void in_child(const char *what, int (*body)(void));
/* Makes the system call `number` with `argument`; the child of it stores 1 at `flag` and
 * exits with 7, touching no stack: for `vfork` and `rfork` with `RFMEM`. */
struct result share_and_exit(uint64_t number, uint64_t argument, volatile int *flag);
/* Waits for one byte of the pipe at 8 and 9, and writes one: how processes of a test wait
 * for each other without a time. */
void hold(void);
void release(void);
/* Sleeps for about this long, by `thr_suspend`. */
void pause_milliseconds(uint64_t milliseconds);

/* The signal actions of the tests, laid out as the kernel has them. */
typedef void handler_t(int, uint64_t *, void *);
struct action {
	handler_t *handler;
	int flags;
	uint32_t mask[4];
};
struct result set_action(int signal, handler_t *handler, int flags);
struct result set_mask(int how, uint32_t low);
uint32_t current_mask(void);

void test_processes(void);
void test_credentials(void);
void test_signals(void);
void test_threads(void);
void test_memory(void);
/* Not compared with stock: the stress test. */
void mode_stress(void);
void test_identity(void);
void test_files(void);
void test_missing(void);
void test_execve(void);
void test_paths(void);
void test_status(void);
void test_handles(void);
void test_files_in_capability_mode(void);
void test_capability_mode(void);
void test_endings(void);
/* What only our kernel's test runs: it starts a second thread, and sends signals. */
void mode_waits(void);
void mode_beside(void);
void mode_execve(const uint64_t *words);
