/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it runs on stock FreeBSD, for which we have no Swift.
 *
 * `mmap` and its sisters. Faults are taken by a handler, which ends the child that had one.
 */
#include "calls.h"

#define	READ		1
#define	WRITE		2
#define	SHARED		0x1
#define	PRIVATE		0x2
#define	FIXED		0x10
#define	STACK		0x400
#define	ANON		0x1000
#define	GUARD		0x2000
#define	EXCL		0x4000
#define	PROT_MAX(p)	((uint64_t)(p) << 16)

#define	map(at, length, prot, flags, fd, offset) \
	call6(SYS_mmap, (uint64_t)(at), (length), (prot), (flags), (uint64_t)(int64_t)(fd), (offset))
#define	anonymous(at, length, prot, flags)	map(at, length, prot, (flags) | ANON, -1, 0)

/* The handler of a fault ends the process: 0x10 with the signal and the code in it. */
static void
fault(int signal, uint64_t *information, void *context)
{
	(void)context;
	for (;;)
		(void)call1(SYS_exit, 0x80 | (signal & 15) << 3 | (((uint32_t *)information)[2] & 7));
}

static volatile uint8_t *target;

static int
reads(void)
{
	return (*target);
}

static int
writes(void)
{
	*target = 1;
	return (0);
}

static uint8_t *
pages(uint64_t count, int prot, int flags)
{
	struct result result = anonymous(0, count * 4096, prot, flags);

	if (result.failed)
		show("pages", result);
	return ((uint8_t *)result.value);
}

static void
refusals(void)
{
	show("mmap, unknown protection", anonymous(0, 4096, 8, PRIVATE));
	show("mmap, unknown maximum", anonymous(0, 4096, PROT_MAX(8), PRIVATE));
	show("mmap, more than the maximum", anonymous(0, 4096, READ | WRITE | PROT_MAX(READ), PRIVATE));
	show("mmap of nothing", anonymous(0, 0, READ, PRIVATE));
	show("mmap, anonymous with a descriptor", map(0, 4096, READ, ANON | PRIVATE, 3, 0));
	show("mmap, anonymous with an offset", map(0, 4096, READ, ANON | PRIVATE, -1, 4096));
	show("mmap, shared and private", anonymous(0, 4096, READ, SHARED | PRIVATE));
	show("mmap, exclusive without a place", anonymous(0, 4096, READ, PRIVATE | EXCL));
	show("mmap, a stack that is not written", anonymous(0, 65536, READ, STACK));
	static const uint64_t unknown[] = { 0x4, 0x100, 0x8000, 0x10000, 0x100000, 0x800000 };
	for (int i = 0; i < 6; i++)
		show("mmap, an unknown flag", anonymous(0, 4096, READ, PRIVATE | unknown[i]));
	show_success("mmap, the old flags", anonymous(0, 4096, READ, PRIVATE | 0x60));
	show_success("mmap, flags that change nothing",
	    anonymous(0, 4096, READ, PRIVATE | 0x200 | 0x800 | 0x20000 | 0x40000));
	show("mmap, a guard with access", anonymous(0, 4096, READ, GUARD));
	show("mmap, a guard that is shared", map(0, 4096, 0, GUARD | SHARED, -1, 0));
	show("mmap, too small an alignment", anonymous(0, 4096, READ, PRIVATE | 11u << 24));
	show("mmap, too large an alignment", anonymous(0, 4096, READ, PRIVATE | 64u << 24));
	struct result aligned = anonymous(0, 4096, READ, PRIVATE | 21u << 24);
	say("an aligned mapping is aligned", !aligned.failed && (aligned.value & 0x1fffff) == 0);
	show("mmap of everything", anonymous(0, (uint64_t)-1, READ, PRIVATE));
	show("mmap of half of everything", anonymous(0, 1ull << 62, READ, PRIVATE));
	show("mmap, fixed and not aligned", anonymous(0x20000001, 4096, READ, PRIVATE | FIXED));
	show("mmap, fixed at nothing", anonymous(0, 4096, READ, PRIVATE | FIXED));
	show("mmap, fixed in the kernel", anonymous(KERNELS, 4096, READ, PRIVATE | FIXED));
}

static void
anonymous_memory(void)
{
	uint8_t *at = pages(4, READ | WRITE, PRIVATE);

	say("it is zeros", at[0] | at[4 * 4096 - 1]);
	at[0] = 7;
	at[4096] = 8;
	say("and holds what is written", at[0] + at[4096]);
	struct result same = anonymous(at, 4096, READ | WRITE, PRIVATE | FIXED);
	say("fixed goes where it is said", same.value == (uint64_t)at);
	say("in the place of what was there", at[0]);
	say("and leaves the rest", at[4096]);
	show("mmap, exclusive where something is", anonymous(at, 4096, READ, PRIVATE | FIXED | EXCL));
	show_success("mmap with a hint that is taken", anonymous(at, 4096, READ, PRIVATE));

	show("munmap of nothing", call2(SYS_munmap, at, 0));
	show("munmap in the kernel", call2(SYS_munmap, KERNELS, 4096));
	show("munmap that wraps", call2(SYS_munmap, -4096, 8192));
	show("munmap of one byte in the middle of a page", call2(SYS_munmap, at + 4096 + 100, 1));
	target = at + 4096;
	in_child("a read where nothing is", reads);
	say("the next page stays", at[2 * 4096]);
	show("munmap where nothing is", call2(SYS_munmap, at + 4096, 4096));
	(void)call2(SYS_munmap, at, 4 * 4096);
}

static void
protections(void)
{
	uint8_t *at = pages(2, READ | WRITE, PRIVATE);

	at[0] = 3;
	show("mprotect to read", call3(SYS_mprotect, at, 4096, READ));
	say("it is read", at[0]);
	target = at;
	in_child("a write to it", writes);
	show("mprotect to nothing", call3(SYS_mprotect, at, 1, 0));
	in_child("a read of nothing", reads);
	show("mprotect back", call3(SYS_mprotect, at, 4096, READ | WRITE));
	say("it is still there", at[0]);
	show("mprotect, unknown bits", call3(SYS_mprotect, at, 4096, 8));
	show("mprotect, more than its maximum says", call3(SYS_mprotect, at, 4096, WRITE | PROT_MAX(READ)));
	show("mprotect that wraps", call3(SYS_mprotect, -4096, 8192, READ));
	show("mprotect of nothing", call3(SYS_mprotect, at, 0, READ));
	show("mprotect with a maximum", call3(SYS_mprotect, at, 4096, READ | PROT_MAX(READ)));
	show("mprotect past it", call3(SYS_mprotect, at, 4096, READ | WRITE));
	show("mprotect past it, two pages", call3(SYS_mprotect, at, 8192, READ | WRITE));
	at[4096] = 1;
	say("the second page is as it was", at[4096]);
	(void)call2(SYS_munmap, at, 8192);
	show("mprotect where nothing is", call3(SYS_mprotect, at, 4096, READ));
	uint8_t *capped = pages(1, READ | PROT_MAX(READ), PRIVATE);
	show("mprotect of a capped mapping", call3(SYS_mprotect, capped, 4096, WRITE));
}

static int
sees_zero(void)
{
	return (*target);
}

static int
writes_five(void)
{
	*target = 5;
	return (0);
}

static void
inheritance(void)
{
	uint8_t *at = pages(1, READ | WRITE, PRIVATE);

	at[0] = 9;
	target = at;
	show("minherit, no such way", call3(SYS_minherit, at, 4096, 7));
	show("minherit, no such way and nothing", call3(SYS_minherit, at, 0, 7));
	show("minherit that wraps", call3(SYS_minherit, -4096, 8192, 0));
	in_child("a child writes its copy", writes_five);
	say("the parent's is", at[0]);
	show("minherit, share", call3(SYS_minherit, at, 4096, 0));
	in_child("a child writes what is shared", writes_five);
	say("the parent's is", at[0]);
	show("minherit, zero", call3(SYS_minherit, at, 4096, 3));
	in_child("a child of zeros", sees_zero);
	show("minherit, none", call3(SYS_minherit, at, 4096, 2));
	in_child("a child without it", reads);
	(void)call2(SYS_munmap, at, 4096);

	uint8_t *shared = pages(1, READ | WRITE, SHARED);
	target = shared;
	in_child("a child of shared anonymous memory", writes_five);
	say("the parent sees", shared[0]);
	uint8_t *private = pages(1, READ | WRITE, PRIVATE);
	private[0] = 2;
	target = private;
	in_child("a child of private memory", writes_five);
	say("the parent sees", private[0]);
}

static int
past_the_end(void)
{
	return (*target);
}

static void
files(void)
{
	show("mmap of no descriptor", map(0, 4096, READ, PRIVATE, -1, 0));
	show("mmap of a closed one", map(0, 4096, READ, PRIVATE, 100, 0));
	show("mmap of a pipe", map(0, 4096, READ, PRIVATE, 8, 0));
	show("mmap, neither shared nor private", map(0, 4096, READ, 0, 3, 0));
	show("mmap of a file written only, to read", map(0, 4096, READ, PRIVATE, 4, 0));
	show("mmap shared to write, of one read only", map(0, 4096, READ | WRITE, SHARED, 3, 0));
	show("mmap, an offset that is negative", map(0, 4096, READ, PRIVATE, 3, -4096));

	struct result first = map(0, 4096, READ, SHARED, 3, 0);
	show_success("mmap of a file", first);
	const uint8_t *bytes = (const uint8_t *)first.value;
	say("its first byte", bytes[0]);
	say("its last", bytes[15]);
	say("after its end", bytes[16] | bytes[4095]);
	show("mprotect of it to write", call3(SYS_mprotect, bytes, 4096, WRITE));

	struct result inside = map(0, 4, READ, PRIVATE, 3, 3);
	say("an offset inside a page is in the address", inside.value & 4095);
	say("the byte there", inside.failed ? 0 : *(const uint8_t *)inside.value);

	struct result own = map(0, 4096, READ | WRITE, PRIVATE, 3, 0);
	uint8_t *copy = (uint8_t *)own.value;
	show_success("mmap, private and written, of one read only", own);
	copy[0] = 'x';
	say("the private copy", copy[0]);
	say("the file's", bytes[0]);

	struct result two = map(0, 8192, READ, PRIVATE, 3, 0);
	target = (uint8_t *)two.value + 4096;
	in_child("a read of a page past the file's end", past_the_end);

	/* `fd` 4 is written only, and `fd` 5 reads the same file, which is empty. */
	struct result write_only = map(0, 4096, WRITE, SHARED, 4, 0);
	show_success("mmap shared to write, of one written only", write_only);

	(void)call2(SYS_munmap, first.value, 4096);
	(void)call2(SYS_munmap, inside.value, 4);
	(void)call2(SYS_munmap, own.value, 4096);
	(void)call2(SYS_munmap, two.value, 8192);
}

static void
stack_and_guard(void)
{
	struct result stack = anonymous(0, 16 * 4096, READ | WRITE, STACK);
	uint8_t *at = (uint8_t *)stack.value;

	show_success("mmap of a stack", stack);
	at[16 * 4096 - 1] = 1;
	at[8 * 4096] = 2;
	say("it grows down", at[16 * 4096 - 1] + at[8 * 4096]);
	(void)call2(SYS_munmap, at, 16 * 4096);
	struct result guard = map(0, 4096, 0, GUARD, -1, 0);
	show("mmap of a guard that is anonymous", anonymous(0, 4096, 0, GUARD));
	show_success("mmap of a guard", guard);
	target = (uint8_t *)guard.value;
	in_child("a read of a guard", reads);
	show("mprotect of a guard", call3(SYS_mprotect, guard.value, 4096, READ));
	in_child("a read of it still", reads);
	(void)call2(SYS_munmap, guard.value, 4096);
}

static void
advice(void)
{
	static uint8_t vector[8];
	uint8_t *at = pages(3, READ | WRITE, PRIVATE);

	show("madvise, no such advice", call3(SYS_madvise, at, 4096, 11));
	show("madvise, a negative one", call3(SYS_madvise, at, 4096, -1));
	show("madvise in the kernel", call3(SYS_madvise, KERNELS, 4096, 0));
	show("madvise that wraps", call3(SYS_madvise, -4096, 8192, 0));
	for (int behaviour = 0; behaviour < 11; behaviour++)
		show("madvise", call3(SYS_madvise, at, 4096, behaviour));

	at[0] = 1;
	for (int i = 0; i < 8; i++)
		vector[i] = 0x55;
	show("mincore", call3(SYS_mincore, at, 3 * 4096, vector));
	say("the written page is there", vector[0] & 1);
	say("the untouched one", vector[2] & 1);
	say("the byte after is left", vector[3]);
	show("mincore, a vector nowhere", call3(SYS_mincore, at, 4096, NOWHERE));
	show("mincore in the kernel", call3(SYS_mincore, KERNELS, 4096, vector));
	show("msync", call3(SYS_msync, at, 3 * 4096, 0));
	show("msync of nothing", call3(SYS_msync, at, 0, 0));
	show("msync, both ways", call3(SYS_msync, at, 4096, 3));
	show("msync that wraps", call3(SYS_msync, -4096, 8192, 0));
	(void)call2(SYS_munmap, at + 4096, 4096);
	show("mincore over a hole", call3(SYS_mincore, at, 3 * 4096, vector));
	show("mincore where nothing is", call3(SYS_mincore, at + 4096, 4096, vector));
	show("msync over a hole", call3(SYS_msync, at, 3 * 4096, 0));
	show("msync where nothing is", call3(SYS_msync, at + 4096, 4096, 0));
}

static int
locking(void)
{
	static uint64_t limit[2];
	uint8_t *at = pages(1, READ | WRITE, PRIVATE);

	show("setrlimit of locked memory", call2(SYS_setrlimit, 6, limit));
	show("mlock that wraps", call2(SYS_mlock, -4096, 8192));
	show("mlock past the limit", call2(SYS_mlock, at, 4096));
	show("munlock that wraps", call2(SYS_munlock, -4096, 8192));
	uint8_t *gone = pages(1, READ, PRIVATE);
	(void)call2(SYS_munmap, gone, 4096);
	show("munlock where nothing is", call2(SYS_munlock, gone, 4096));
	show("mlockall of no kind", call1(SYS_mlockall, 0));
	show("mlockall, an unknown kind", call1(SYS_mlockall, 4));
	show("mlockall past the limit", call1(SYS_mlockall, 1));
	show("munlockall", call0(SYS_munlockall));
	return (0);
}

/* The data segment, which only amd64 moves by a call. */
static int
data(void)
{
	struct result end = call1(SYS_break, 0);

#ifndef __x86_64__
	show("break", end);
#else
	uint8_t *old = (uint8_t *)end.value;
	uint64_t page = (end.value + 4095) & ~4095ull;

	show_success("break, asking", end);
	struct result more = call1(SYS_break, page + 8192 - 100);
	say("break grows to the next page", more.value == page + 8192);
	old[0] = 1;
	((uint8_t *)page)[8191] = 2;
	say("it holds", old[0] + ((uint8_t *)page)[8191]);
	say("asking again says so", call1(SYS_break, 0).value == page + 8192);
	show_success("break shrinks", call1(SYS_break, page));
	target = (uint8_t *)page;
	in_child("a read past the end", reads);
	show("break too far", call1(SYS_break, page + (1ull << 40)));
#endif
	return (0);
}

static int
in_capability_mode(void)
{
	show("cap_enter", call0(SYS_cap_enter));
	show_success("mmap", anonymous(0, 4096, READ, PRIVATE));
	show_success("mmap of a file", map(0, 4096, READ, SHARED, 3, 0));
	return (0);
}

void
test_memory(void)
{
	(void)set_action(10, fault, 0x40);
	(void)set_action(11, fault, 0x40);
	refusals();
	anonymous_memory();
	protections();
	inheritance();
	files();
	stack_and_guard();
	advice();
	in_child("locking", locking);
	in_child("the data segment", data);
	in_child("memory in capability mode", in_capability_mode);
	(void)set_action(10, 0, 0);
	(void)set_action(11, 0, 0);
}
