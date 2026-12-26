/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it runs on stock FreeBSD, for which we have no Swift.
 *
 * The call tests: a static program that runs on stock and on our kernel, whose output must be
 * the same. tests/calls/README says how a call is added, and what descriptors it starts with.
 */
#include "calls.h"

/*
 * The note by which stock knows a program as FreeBSD's, which its `crt1.o` would bring. The
 * linker marks the file itself for amd64 and arm64, and not for riscv64.
 */
__asm__(".pushsection .note.tag, \"a\", %note\n\t.p2align 2\n\t.long 8, 4, 1\n\t.asciz \"FreeBSD\"\n"
    "\t.long 1500000\n\t.popsection");

/* MARK: Calls */

#if defined(__x86_64__)
struct result
call6(uint64_t number, uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e, uint64_t f)
{
	register uint64_t r10 __asm__("r10") = d, r8 __asm__("r8") = e, r9 __asm__("r9") = f;
	uint64_t rax = number, rdx = c;
	unsigned char carry;

	__asm__ volatile("syscall; setc %1"
	    : "+a"(rax), "=qm"(carry), "+d"(rdx), "+r"(r10), "+r"(r8), "+r"(r9)
	    : "D"(a), "S"(b) : "rcx", "r11", "memory", "cc");
	return ((struct result){ carry, rax, rdx });
}

struct result
call_on_stack(uint64_t number, uint64_t stack)
{
	uint64_t rax = number, rdx = KEPT;
	unsigned char carry;

	__asm__ volatile("movq %%rsp, %%rbx; movq %4, %%rsp; syscall; movq %%rbx, %%rsp; setc %1"
	    : "+a"(rax), "=qm"(carry), "+d"(rdx) : "D"((uint64_t)-1), "r"(stack), "S"((uint64_t)0)
	    : "rbx", "rcx", "r8", "r9", "r10", "r11", "memory", "cc");
	return ((struct result){ carry, rax, rdx });
}
#elif defined(__aarch64__)
struct result
call6(uint64_t number, uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e, uint64_t f)
{
	register uint64_t x8 __asm__("x8") = number, x0 __asm__("x0") = a, x1 __asm__("x1") = b;
	register uint64_t x2 __asm__("x2") = c, x3 __asm__("x3") = d, x4 __asm__("x4") = e;
	register uint64_t x5 __asm__("x5") = f;
	uint64_t carry;

	__asm__ volatile("svc #0; cset %0, cs"
	    : "=r"(carry), "+r"(x0), "+r"(x1), "+r"(x2), "+r"(x3), "+r"(x4), "+r"(x5), "+r"(x8)
	    : : "memory", "cc");
	return ((struct result){ carry, x0, x1 });
}
#elif defined(__riscv)
struct result
call6(uint64_t number, uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e, uint64_t f)
{
	register uint64_t t0 __asm__("t0") = number, a0 __asm__("a0") = a, a1 __asm__("a1") = b;
	register uint64_t a2 __asm__("a2") = c, a3 __asm__("a3") = d, a4 __asm__("a4") = e;
	register uint64_t a5 __asm__("a5") = f;

	__asm__ volatile("ecall"
	    : "+r"(t0), "+r"(a0), "+r"(a1), "+r"(a2), "+r"(a3), "+r"(a4), "+r"(a5) : : "memory");
	return ((struct result){ t0, a0, a1 });
}
#endif

/* The compiler calls these although there is no library. */
void *
memset(void *to, int byte, size_t length)
{
	for (volatile char *at = to; length > 0; length--)
		*at++ = byte;
	return (to);
}

void *
memcpy(void *to, const void *from, size_t length)
{
	const volatile char *source = from;

	for (volatile char *at = to; length > 0; length--)
		*at++ = *source++;
	return (to);
}

/* MARK: Processes */

void
in_child(const char *what, int (*body)(void))
{
	static int status;
	struct result child = call0(SYS_fork);

	if (!child.failed && child.value == 0) {
		int code = body();

		for (;;)
			(void)call1(SYS_exit, code);
	}
	if (child.failed) {
		show(what, child);
		return;
	}
	status = -1;
	struct result found = call3(SYS_wait4, child.value, &status, 0);
	put(what);
	if (found.failed || found.value != child.value) {
		show(" is not waited for", found);
		return;
	}
	put(" ends with ");
	put_number((uint32_t)status);
	end_line();
}

struct result
share_and_exit(uint64_t number, uint64_t argument, volatile int *flag)
{
#if defined(__x86_64__)
	uint64_t rax = number, rdi = argument;
	unsigned char carry;

	__asm__ volatile("syscall\n\tjc 1f\n\ttestq %%rax, %%rax\n\tjnz 1f\n\t"
	    "movl $1, (%3)\n\tmovl $7, %%edi\n\tmovl $1, %%eax\n\tsyscall\n1:\tsetc %2"
	    : "+a"(rax), "+D"(rdi), "=qm"(carry) : "b"(flag) : "rcx", "rdx", "r11", "memory", "cc");
	return ((struct result){ carry, rax, 0 });
#elif defined(__aarch64__)
	register uint64_t x8 __asm__("x8") = number, x0 __asm__("x0") = argument;
	register volatile int *x9 __asm__("x9") = flag;
	uint64_t carry;

	__asm__ volatile("svc #0\n\tb.cs 1f\n\tcbnz x0, 1f\n\tmov w10, #1\n\tstr w10, [x9]\n\t"
	    "mov x0, #7\n\tmov x8, #1\n\tsvc #0\n1:\tcset %0, cs"
	    : "=r"(carry), "+r"(x0), "+r"(x8) : "r"(x9) : "x1", "x10", "memory", "cc");
	return ((struct result){ carry, x0, 0 });
#elif defined(__riscv)
	register uint64_t t0 __asm__("t0") = number, a0 __asm__("a0") = argument;
	register volatile int *a2 __asm__("a2") = flag;

	__asm__ volatile("ecall\n\tbnez t0, 1f\n\tbnez a0, 1f\n\tli t1, 1\n\tsw t1, 0(a2)\n\t"
	    "li a0, 7\n\tli t0, 1\n\tecall\n1:"
	    : "+r"(t0), "+r"(a0) : "r"(a2) : "a1", "t1", "memory");
	return ((struct result){ t0, a0, 0 });
#endif
}

void
hold(void)
{
	static char byte;

	(void)call3(SYS_read, 8, &byte, 1);
}

void
release(void)
{
	(void)call3(SYS_write, 9, "x", 1);
}

void
pause_milliseconds(uint64_t milliseconds)
{
	uint64_t time[2] = { milliseconds / 1000, milliseconds % 1000 * 1000000 };

	(void)call1(SYS_thr_suspend, time);
}

struct result
set_action(int signal, handler_t *handler, int flags)
{
	struct action action = { handler, flags, { 0, 0, 0, 0 } };

	return (call3(SYS_sigaction, signal, &action, 0));
}

struct result
set_mask(int how, uint32_t low)
{
	uint32_t set[4] = { low, 0, 0, 0 };

	return (call3(SYS_sigprocmask, how, set, 0));
}

uint32_t
current_mask(void)
{
	uint32_t set[4] = { 0, 0, 0, 0 };

	(void)call3(SYS_sigprocmask, 1, 0, set);
	return (set[0]);
}

/* MARK: The transcript */

static char line[256];
static size_t used;

void
put(const char *text)
{
	while (*text != '\0' && used < sizeof(line) - 1)
		line[used++] = *text++;
}

void
put_number(uint64_t number)
{
	char digits[19] = "0x0000000000000000";
	int first = 2;

	for (int at = 17; at >= 2; at--, number >>= 4)
		digits[at] = "0123456789abcdef"[number & 15];
	while (first < 17 && digits[first] == '0')
		first++;
	put("0x");
	put(digits + first);
}

void
end_line(void)
{
	line[used++] = '\n';
	(void)call3(SYS_write, 1, line, used);
	used = 0;
}

void
show(const char *what, struct result result)
{
	put(what);
	if (result.failed) {
		put(": errno ");
		put_number(result.value);
	} else {
		put(" = ");
		put_number(result.value);
		put(" ");
		put_number(result.second);
	}
	end_line();
}

void
show_success(const char *what, struct result result)
{
	if (result.failed) {
		show(what, result);
		return;
	}
	put(what);
	put(" succeeded");
	end_line();
}

void
say(const char *what, uint64_t value)
{
	put(what);
	put(" is ");
	put_number(value);
	end_line();
}

/* MARK: Start */

static int
is(const char *a, const char *b)
{
	while (*a != '\0' && *a == *b)
		a++, b++;
	return (*a == *b);
}

/* `words` is what the kernel leaves at the start: the count, the arguments, a zero. */
__attribute__((used, noreturn)) void
start(const uint64_t *words)
{
	const char *mode = words[0] > 1 ? (const char *)words[2] : "";

	if (words[0] > 1)
		mode_execve(words);
	if (is(mode, "waits")) {
		mode_waits();
	} else if (is(mode, "beside")) {
		mode_beside();
	} else if (is(mode, "stress")) {
		mode_stress();
	} else {
		/* Each family's part. Capability mode is last: there is no way back. */
		test_identity();
		test_files();
		test_missing();
		test_execve();
		test_processes();
		test_credentials();
		test_signals();
		test_threads();
		test_memory();
		test_paths();
		test_status();
		test_handles();
		test_capability_mode();
		test_files_in_capability_mode();
		test_endings();
	}
	for (;;)
		(void)call1(SYS_exit, 3);
}

/* The kernel passes the address of the words in the first argument's register. */
#if defined(__x86_64__)
__asm__(".globl _start\n_start:\n\tandq $-16, %rsp\n\tcall start\n");
#elif defined(__aarch64__)
__asm__(".globl _start\n_start:\n\tbl start\n");
#elif defined(__riscv)
__asm__(".globl _start\n_start:\n\tcall start\n");
#endif
