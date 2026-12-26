/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it runs on stock FreeBSD, for which we have no Swift.
 *
 * What a new program finds: its starting registers, its stack and its auxiliary vector. It
 * prints what must be the same on stock and on our kernel, which is what does not depend on
 * where things are: types, distances and rules. tests/execve/README says how its transcripts
 * are recorded. With the argument "signal" it also prints the bytes that a handler returns to.
 */
#include <sys/syscall.h>
#include <stddef.h>
#include <stdint.h>

/* AT_* of sys/elf_common.h. */
enum {
	T_NULL = 0, T_PHDR = 3, T_PHENT = 4, T_PHNUM = 5, T_PAGESZ = 6, T_BASE = 7, T_FLAGS = 8,
	T_ENTRY = 9, T_EXECPATH = 15, T_CANARY = 16, T_CANARYLEN = 17, T_OSRELDATE = 18,
	T_PAGESIZES = 20, T_PAGESIZESLEN = 21, T_STACKPROT = 23, T_EHDRFLAGS = 24, T_ARGC = 28,
	T_ARGV = 29, T_ENVC = 30, T_ENVV = 31, T_PS_STRINGS = 32, T_KPRELOAD = 34,
	T_USRSTACKBASE = 35, T_USRSTACKLIM = 36,
};

#if defined(__x86_64__)
#define	REGISTERS 17	/* rax rbx rcx rdx rsi rdi rbp rsp r8..r15 rflags */
__asm__(".globl _start\n_start:\n"
    "\tmovq %rax, saved+0(%rip)\n\tmovq %rbx, saved+8(%rip)\n\tmovq %rcx, saved+16(%rip)\n"
    "\tmovq %rdx, saved+24(%rip)\n\tmovq %rsi, saved+32(%rip)\n\tmovq %rdi, saved+40(%rip)\n"
    "\tmovq %rbp, saved+48(%rip)\n\tmovq %rsp, saved+56(%rip)\n\tmovq %r8, saved+64(%rip)\n"
    "\tmovq %r9, saved+72(%rip)\n\tmovq %r10, saved+80(%rip)\n\tmovq %r11, saved+88(%rip)\n"
    "\tmovq %r12, saved+96(%rip)\n\tmovq %r13, saved+104(%rip)\n\tmovq %r14, saved+112(%rip)\n"
    "\tmovq %r15, saved+120(%rip)\n\tpushfq\n\tpopq %rax\n\tmovq %rax, saved+128(%rip)\n"
    "\tleaq saved(%rip), %rsi\n\tandq $-16, %rsp\n\tcall start\n");
#define	WORDS	5	/* rdi */
#define	STACK	7
#elif defined(__aarch64__)
#define	REGISTERS 32	/* x0..x30 sp */
__asm__(".globl _start\n_start:\n"
    "\tsub sp, sp, #256\n"
    "\tstp x0, x1, [sp, #0]\n\tstp x2, x3, [sp, #16]\n\tstp x4, x5, [sp, #32]\n"
    "\tstp x6, x7, [sp, #48]\n\tstp x8, x9, [sp, #64]\n\tstp x10, x11, [sp, #80]\n"
    "\tstp x12, x13, [sp, #96]\n\tstp x14, x15, [sp, #112]\n\tstp x16, x17, [sp, #128]\n"
    "\tstp x18, x19, [sp, #144]\n\tstp x20, x21, [sp, #160]\n\tstp x22, x23, [sp, #176]\n"
    "\tstp x24, x25, [sp, #192]\n\tstp x26, x27, [sp, #208]\n\tstp x28, x29, [sp, #224]\n"
    "\tstr x30, [sp, #240]\n\tadd x1, sp, #256\n\tstr x1, [sp, #248]\n"
    "\tmov x1, sp\n\tbl start\n");
#define	WORDS	0
#define	STACK	31
#elif defined(__riscv)
#define	REGISTERS 31	/* x1..x31 */
__asm__(".globl _start\n_start:\n"
    "\taddi sp, sp, -256\n\tsd x1, 0(sp)\n\tsd x5, 32(sp)\n\taddi x5, sp, 256\n\tsd x5, 8(sp)\n"
    "\tsd x3, 16(sp)\n\tsd x4, 24(sp)\n\tsd x6, 40(sp)\n\tsd x7, 48(sp)\n"
    "\tsd x8, 56(sp)\n\tsd x9, 64(sp)\n\tsd x10, 72(sp)\n\tsd x11, 80(sp)\n"
    "\tsd x12, 88(sp)\n\tsd x13, 96(sp)\n\tsd x14, 104(sp)\n\tsd x15, 112(sp)\n"
    "\tsd x16, 120(sp)\n\tsd x17, 128(sp)\n\tsd x18, 136(sp)\n\tsd x19, 144(sp)\n"
    "\tsd x20, 152(sp)\n\tsd x21, 160(sp)\n\tsd x22, 168(sp)\n\tsd x23, 176(sp)\n"
    "\tsd x24, 184(sp)\n\tsd x25, 192(sp)\n\tsd x26, 200(sp)\n\tsd x27, 208(sp)\n"
    "\tsd x28, 216(sp)\n\tsd x29, 224(sp)\n\tsd x30, 232(sp)\n\tsd x31, 240(sp)\n"
    "\tmv a1, sp\n\tcall start\n");
#define	WORDS	9	/* a0 */
#define	STACK	1
#endif

__asm__(".pushsection .note.tag, \"a\", %note\n\t.p2align 2\n\t.long 8, 4, 1\n\t.asciz \"FreeBSD\"\n"
    "\t.long 1500000\n\t.popsection");

uint64_t saved[32];
/* Where _start put the registers: `saved` on amd64, the stack elsewhere. */
static const uint64_t *taken;

static char line[256];
static size_t used;

static long
call(long number, long a, long b, long c)
{
#if defined(__x86_64__)
	long rax = number, rdx = c;

	__asm__ volatile("syscall" : "+a"(rax), "+d"(rdx) : "D"(a), "S"(b)
	    : "rcx", "r8", "r9", "r10", "r11", "memory", "cc");
	return (rax);
#elif defined(__aarch64__)
	register long x8 __asm__("x8") = number, x0 __asm__("x0") = a, x1 __asm__("x1") = b;
	register long x2 __asm__("x2") = c;

	__asm__ volatile("svc #0" : "+r"(x0), "+r"(x1), "+r"(x2), "+r"(x8) : : "memory", "cc");
	return (x0);
#elif defined(__riscv)
	register long t0 __asm__("t0") = number, a0 __asm__("a0") = a, a1 __asm__("a1") = b;
	register long a2 __asm__("a2") = c;

	__asm__ volatile("ecall" : "+r"(t0), "+r"(a0), "+r"(a1), "+r"(a2) : : "memory");
	return (a0);
#endif
}

static void
put(const char *text)
{
	while (*text != '\0' && used < sizeof(line) - 1)
		line[used++] = *text++;
}

static void
number(uint64_t value)
{
	char digits[24];
	int at = sizeof(digits);

	digits[--at] = '\0';
	do {
		digits[--at] = '0' + value % 10;
		value /= 10;
	} while (value != 0);
	put(digits + at);
}

static void
end(void)
{
	line[used++] = '\n';
	(void)call(SYS_write, 1, (long)line, used);
	used = 0;
}

static void
say(const char *what, uint64_t value)
{
	put(what);
	put(" ");
	number(value);
	end();
}

static size_t
length(const char *text)
{
	size_t count = 0;

	while (text[count] != '\0')
		count++;
	return (count);
}

struct auxiliary {
	uint64_t type, value;
};

static const struct auxiliary *vector;

static uint64_t
find(uint64_t type)
{
	for (const struct auxiliary *at = vector; at->type != T_NULL; at++)
		if (at->type == type)
			return (at->value);
	return (~0ull);
}

/* MARK: The registers */

static void
registers(const uint64_t *words)
{
	uint64_t entry = find(T_ENTRY), pointer = (uint64_t)words;

	say("the first argument is the address of the count", taken[WORDS] == pointer);
#if defined(__x86_64__)
	say("the stack is below it as stock's rule has it", taken[STACK] == ((pointer - 8) & ~15ull) + 8);
	say("the flags that a program may set", taken[16] & 0xcd5);
#else
	say("the stack is below it as stock's rule has it", taken[STACK] == (pointer & ~15ull));
#endif
#if defined(__aarch64__)
	say("the link register is the entry", taken[30] == entry);
#elif defined(__riscv)
	say("the return address is the entry", taken[0] == entry);
#else
	(void)entry;
#endif
	put("registers that are not zero:");
	for (int at = 0; at < REGISTERS; at++) {
		if (at == WORDS || at == STACK || taken[at] == 0)
			continue;
#if defined(__x86_64__)
		if (at == 16)
			continue;
#elif defined(__aarch64__)
		if (at == 30)
			continue;
#elif defined(__riscv)
		if (at == 0)
			continue;
#endif
		put(" ");
		number(at);
	}
	end();
}

/* MARK: The vector */

static void
types(void)
{
	put("types:");
	for (const struct auxiliary *at = vector; at->type != T_NULL; at++) {
		/* Stock's vDSO on amd64, which we have none of. */
		if (at->type == T_KPRELOAD)
			continue;
		put(" ");
		number(at->type);
	}
	end();
}

static void
values(uint64_t argc, const char **argv, uint64_t envc, const char **envp)
{
	const uint64_t *strings = (const uint64_t *)find(T_PS_STRINGS);
	const char *path = (const char *)find(T_EXECPATH);
	uint64_t canary = find(T_CANARY), sizes = find(T_PAGESIZES), psstrings = (uint64_t)strings;
	const struct auxiliary *last = vector;

	say("AT_PHENT", find(T_PHENT));
	say("AT_PHNUM", find(T_PHNUM));
	say("AT_PHDR", find(T_PHDR));
	say("AT_ENTRY", find(T_ENTRY));
	say("AT_BASE", find(T_BASE));
	say("AT_FLAGS", find(T_FLAGS));
	say("AT_EHDRFLAGS", find(T_EHDRFLAGS));
	say("AT_PAGESZ", find(T_PAGESZ));
	say("AT_OSRELDATE", find(T_OSRELDATE));
	say("AT_CANARYLEN", find(T_CANARYLEN));
	say("AT_PAGESIZESLEN", find(T_PAGESIZESLEN));
	say("AT_STACKPROT", find(T_STACKPROT));
	say("the first page size", *(const uint64_t *)sizes);
	say("AT_ARGC", find(T_ARGC) == argc);
	say("AT_ARGV", find(T_ARGV) == (uint64_t)argv);
	say("AT_ENVC", find(T_ENVC) == envc);
	say("AT_ENVV", find(T_ENVV) == (uint64_t)envp);
	say("ps_strings has the vectors", strings[0] == (uint64_t)argv && (uint32_t)strings[1] == argc
	    && strings[2] == (uint64_t)envp && (uint32_t)strings[3] == envc);
	say("the vector follows the environment", (const char **)vector == envp + envc + 1);
	say("the path is", (uint64_t)(path[0] == '/' && path[1] == 'm' && length(path) == 10));
	say("from the path to ps_strings", psstrings - (uint64_t)path);
	say("from the canary to the path", (uint64_t)path - canary);
	say("from the page sizes to the canary", canary - sizes);
	/* The strings end where the page sizes begin, and begin at the first argument. */
	say("from the first argument to the page sizes", sizes - (uint64_t)argv[0]);
	while (last->type != T_NULL)
		last++;
	say("from the vector to the strings", (uint64_t)argv[0] - (uint64_t)vector);
	say("the stack's base is above ps_strings by less than a page",
	    find(T_USRSTACKBASE) - (psstrings + 32) < 4096);
	say("the canary is not zero", *(const uint64_t *)canary != 0);
}

/* MARK: The signal code, for whoever records */

struct action {
	void (*handler)(int);
	int flags;
	unsigned int mask[4];
};

__attribute__((noinline)) static void
handler(int signal)
{
	const unsigned char *at = (const unsigned char *)__builtin_return_address(0);

	(void)signal;
#if defined(__x86_64__)
	at -= 3;
#elif defined(__aarch64__)
	at -= 4;
#endif
	put("the signal code:");
	for (int index = 0; index < 32; index++) {
		put(" ");
		number(at[index]);
		if (used > 200)
			end();
	}
	end();
	(void)call(SYS_exit, 0, 0, 0);
}

static void
signal_code(void)
{
	struct action action = { handler, 0, { 0, 0, 0, 0 } };

	/* SIGTRAP */
	(void)call(SYS_sigaction, 5, (long)&action, 0);
	__builtin_debugtrap();
}

/* MARK: Start */

__attribute__((used, noreturn)) void
start(const uint64_t *words, const uint64_t *save)
{
	uint64_t argc, envc = 0;
	const char **argv, **envp;

	taken = save;
	argc = words[0];
	argv = (const char **)(words + 1);
	envp = argv + argc + 1;
	while (envp[envc] != NULL)
		envc++;
	vector = (const struct auxiliary *)(envp + envc + 1);
	registers(words);
	types();
	values(argc, argv, envc, envp);
	if (argc > 1 && argv[1][0] == 's')
		signal_code();
	for (;;)
		(void)call(SYS_exit, 3, 0, 0);
}
