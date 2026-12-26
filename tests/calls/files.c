/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it runs on stock FreeBSD, for which we have no Swift.
 *
 * Descriptors, and what moves through them. The descriptors are those of tests/calls/README.
 */
#include "calls.h"

struct vector {
	const void *base;
	uint64_t length;
};

static char buffer[64];
/* More than the file size limit. */
static char big[40000];

static void
text(const char *what, const char *at, uint64_t length)
{
	char copy[64];

	for (uint64_t i = 0; i < sizeof(copy) - 1; i++)
		copy[i] = i < length ? at[i] : '\0';
	copy[sizeof(copy) - 1] = '\0';
	put(what);
	put(": \"");
	put(copy);
	put("\"");
	end_line();
}

/* `read`, and what it left. */
static void
get(const char *what, uint64_t file, uint64_t count)
{
	struct result result = call3(SYS_read, file, buffer, count);

	show(what, result);
	if (!result.failed && result.value > 0)
		text("  read", buffer, result.value);
}

static void
descriptors(void)
{
	show("umask(07777)", call1(SYS_umask, 07777));
	show("umask(all ones)", call1(SYS_umask, -1));
	show("umask(022)", call1(SYS_umask, 022));
	show("umask(022)", call1(SYS_umask, 022));

	show("close(-1)", call1(SYS_close, -1));
	show("close(100)", call1(SYS_close, 100));
	show("close(6)", call1(SYS_close, 6));
	show("dup(-1)", call1(SYS_dup, -1));
	show("dup(100)", call1(SYS_dup, 100));
	show("dup(3)", call1(SYS_dup, 3));
	show("close of it, with high bits", call1(SYS_close, 0x700000006ull));
	show("close of it again", call1(SYS_close, 6));
	show("dup2(3, 3)", call2(SYS_dup2, 3, 3));
	show("dup2(100, 100)", call2(SYS_dup2, 100, 100));
	show("dup2(-1, 50)", call2(SYS_dup2, -1, 50));
	show("dup2(3, -1)", call2(SYS_dup2, 3, -1));
	show("dup2(3, 1 << 30)", call2(SYS_dup2, 3, 1 << 30));
	show("dup2(100, 1 << 30)", call2(SYS_dup2, 100, 1 << 30));
	show("dup2(3, 50)", call2(SYS_dup2, 3, 50));
}

static void
reading(void)
{
	/* 50 is 3 once more, so they share the offset. */
	get("read(3, 4)", 3, 4);
	get("read(50, 4)", 50, 4);
	show("close(50)", call1(SYS_close, 50));
	show("read(3, null, 0)", call3(SYS_read, 3, 0, 0));
	show("read(3, the kernel's, 0)", call3(SYS_read, 3, KERNELS, 0));
	show("read(-1, null, 0)", call3(SYS_read, -1, 0, 0));
	get("read of a write-only one", 4, 1);
	show("read(3, nowhere, 4)", call3(SYS_read, 3, NOWHERE, 4));
	show("read(3, the kernel's, 4)", call3(SYS_read, 3, KERNELS, 4));
	show("read(-1, nowhere, 4)", call3(SYS_read, -1, NOWHERE, 4));
	show("read(3, buffer, -1)", call3(SYS_read, 3, buffer, -1));
	show("read(-1, buffer, -1)", call3(SYS_read, -1, buffer, -1));
	/* A length that runs far past the program's memory: the file ends before. */
	get("read(3, 1 << 62)", 3, 1ull << 62);
	get("read at the end", 3, 4);
	show("read at the end, nowhere", call3(SYS_read, 3, NOWHERE, 4));
}

static void
writing(void)
{
	show("write(4, 5)", call3(SYS_write, 4, "hello", 5));
	get("read it back", 5, sizeof(buffer));
	show("write of a read-only one", call3(SYS_write, 3, "x", 1));
	show("write(4, nowhere, 5)", call3(SYS_write, 4, NOWHERE, 5));
	show("write(4, the kernel's, 5)", call3(SYS_write, 4, KERNELS, 5));
	show("write(4, nowhere, 0)", call3(SYS_write, 4, NOWHERE, 0));
	show("write(-1, null, 0)", call3(SYS_write, -1, 0, 0));
	show("write(4, buffer, -1)", call3(SYS_write, 4, buffer, -1));

	/* A pipe without a reader. SIGPIPE is ignored. */
	show("write(7, 1)", call3(SYS_write, 7, "x", 1));
	show("write(7, 0)", call3(SYS_write, 7, "x", 0));
	show("write(9, 3)", call3(SYS_write, 9, "abc", 3));
	get("read(8)", 8, sizeof(buffer));
}

static void
vectors(void)
{
	static struct vector two[2], many[2];
	static char first[3], second[64];
	struct result result;

	two[0] = (struct vector){ "abc", 3 };
	two[1] = (struct vector){ "defg", 4 };
	show("writev(4, 2)", call3(SYS_writev, 4, two, 2));
	many[0] = (struct vector){ first, sizeof(first) };
	many[1] = (struct vector){ second, sizeof(second) };
	result = call3(SYS_readv, 5, many, 2);
	show("readv(5, 2)", result);
	text("  first", first, sizeof(first));
	text("  second", second, result.value > 3 ? result.value - 3 : 0);
	show("writev(9, 2)", call3(SYS_writev, 9, two, 2));
	get("read(8)", 8, sizeof(buffer));
	show("writev(7, 2)", call3(SYS_writev, 7, two, 2));

	show("writev(4, null, 0)", call3(SYS_writev, 4, 0, 0));
	show("writev(-1, null, 0)", call3(SYS_writev, -1, 0, 0));
	show("readv(3, the kernel's, 0)", call3(SYS_readv, 3, KERNELS, 0));
	show("writev(-1, two, 1025)", call3(SYS_writev, -1, two, 1025));
	show("writev(-1, two, -1)", call3(SYS_writev, -1, two, -1));
	show("writev(4, two, high bits and 1)", call3(SYS_writev, 4, two, 0x100000001ull));
	show("writev(-1, nowhere, 1)", call3(SYS_writev, -1, NOWHERE, 1));
	show("readv(-1, nowhere, 1)", call3(SYS_readv, -1, NOWHERE, 1));
	show("writev(-1, two, 2)", call3(SYS_writev, -1, two, 2));
	show("readv(4, two, 2)", call3(SYS_readv, 4, many, 2));

	many[0] = (struct vector){ "x", 0x7fffffffffffffffull };
	many[1] = (struct vector){ "y", 1 };
	show("writev of too much", call3(SYS_writev, -1, many, 2));
	many[0] = (struct vector){ "x", -1ull };
	show("writev of a length below 0", call3(SYS_writev, -1, many, 1));
	many[0] = (struct vector){ NOWHERE, 4 };
	show("writev from nowhere", call3(SYS_writev, 4, many, 1));
	many[0] = (struct vector){ "ok", 2 };
	many[1] = (struct vector){ NOWHERE, 4 };
	show("writev that ends nowhere", call3(SYS_writev, 4, many, 2));

	/* RLIMIT_FSIZE, which the start sets to 32 KiB. SIGXFSZ is ignored. */
	show("write past the limit", call3(SYS_write, 4, big, sizeof(big)));
	show("write at the limit", call3(SYS_write, 4, big, 1));
}

void
test_files(void)
{
	descriptors();
	reading();
	writing();
	vectors();
}
