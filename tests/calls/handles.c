/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it runs on stock FreeBSD, for which we have no Swift.
 *
 * More of what is done with a descriptor: positions, directories, `fcntl`, `ioctl`, locks,
 * pipes and capabilities.
 */
#include "fs.h"

static char buffer[1024];

struct vector {
	const void *base;
	uint64_t length;
};

static void
positions(void)
{
	static struct vector vectors[2] = { { buffer, 2 }, { buffer + 8, 3 } };
	uint64_t file = open_file("h", O_RDWR | O_CREAT);

	(void)call3(SYS_openat, AT_FDCWD, "none", 0);
	show("write", call3(SYS_write, file, "0123456789", 10));
	show("lseek(0, CUR)", call3(SYS_lseek, file, 0, SEEK_CUR));
	show("lseek(2, SET)", call3(SYS_lseek, file, 2, SEEK_SET));
	show("lseek(-1, END)", call3(SYS_lseek, file, -1, SEEK_END));
	show("lseek(1, DATA)", call3(SYS_lseek, file, 1, SEEK_DATA));
	show("lseek(1, HOLE)", call3(SYS_lseek, file, 1, SEEK_HOLE));
	show("lseek(10, DATA)", call3(SYS_lseek, file, 10, SEEK_DATA));
	show("lseek past the end", call3(SYS_lseek, file, 100, SEEK_SET));
	show("lseek before the start", call3(SYS_lseek, file, -1, SEEK_SET));
	show("lseek, no whence", call3(SYS_lseek, file, 0, 5));
	show("lseek(pipe, no whence)", call3(SYS_lseek, PIPE_IN, 0, 5));
	show("lseek(-1)", call3(SYS_lseek, -1, 0, 0));
	show("lseek(device)", call3(SYS_lseek, 2, 0, SEEK_SET));

	call3(SYS_lseek, file, 0, SEEK_SET);
	show("pread", call4(SYS_pread, file, buffer, 4, 3));
	print_bytes("  bytes", buffer, 4);
	show("pread past the end", call4(SYS_pread, file, buffer, 4, 50));
	show("pread before the start", call4(SYS_pread, file, buffer, 4, -1));
	show("pread(pipe)", call4(SYS_pread, PIPE_IN, buffer, 4, 0));
	show("pread(write only)", call4(SYS_pread, 4, buffer, 4, 0));
	show("pread(nowhere)", call4(SYS_pread, file, NOWHERE, 4, 0));
	show("pread, too much", call4(SYS_pread, -1, buffer, 0x8000000000000000ull, 0));
	show("pwrite", call4(SYS_pwrite, file, "ab", 2, 12));
	show("pwrite before the start", call4(SYS_pwrite, file, "ab", 2, -1));
	show("pwrite(read only)", call4(SYS_pwrite, 3, "ab", 2, 0));
	show("pwrite(pipe)", call4(SYS_pwrite, PIPE_OUT, "ab", 2, 0));
	show("the offset has not moved", call3(SYS_lseek, file, 0, SEEK_CUR));
	memset(buffer, '.', 32);
	show("preadv", call4(SYS_preadv, file, vectors, 2, 9));
	print_bytes("  bytes", buffer, 12);
	show("pwritev", call4(SYS_pwritev, file, vectors, 2, 1));
	show("preadv, no vectors", call4(SYS_preadv, file, NOWHERE, 1, 0));
	show("pwritev, too many", call4(SYS_pwritev, -1, NOWHERE, 1025, 0));
	show("preadv(-1)", call4(SYS_preadv, -1, vectors, 2, 0));

	/* copy_file_range */
	{
		uint64_t out = open_file("h2", O_RDWR | O_CREAT);
		static int64_t from, to;

		from = 1, to = 2;
		show("copy_file_range", call6(SYS_copy_file_range, file, (uint64_t)&from, out, (uint64_t)&to, 5, 0));
		say("  from", from);
		say("  to", to);
		call3(SYS_lseek, file, 0, SEEK_SET);
		show("copy_file_range, the offsets", call6(SYS_copy_file_range, file, 0, out, 0, 1000, 0));
		show("  again", call6(SYS_copy_file_range, file, 0, out, 0, 1000, 0));
		show("copy_file_range, a flag", call6(SYS_copy_file_range, file, 0, out, 0, 1, 1));
		show("copy_file_range(-1)", call6(SYS_copy_file_range, -1, 0, out, 0, 1, 0));
		show("copy_file_range to a reader", call6(SYS_copy_file_range, file, 0, 3, 0, 1, 0));
		show("copy_file_range from a pipe", call6(SYS_copy_file_range, PIPE_IN, 0, out, 0, 1, 0));
		show("copy_file_range, nowhere", call6(SYS_copy_file_range, file, (uint64_t)NOWHERE, out, 0, 1, 0));
		close_file(out);
		call1(SYS_unlink, "h2");
	}
	close_file(file);
}

/* Whether one name comes before another. */
static int
before(const char *a, const char *b)
{
	while (*a != '\0' && *a == *b)
		a++, b++;
	return ((unsigned char)*a < (unsigned char)*b);
}

/*
 * The entries in the order of their names: the filesystem's order, and its offsets, are not
 * compared (ours differ from stock's: see the report of this work).
 */
static void
print_entries(const unsigned char *entries, uint64_t length)
{
	const char *last = "";

	for (;;) {
		const struct dirent *next = 0;
		uint64_t rest = 0;

		for (uint64_t at = 0; at < length;) {
			const struct dirent *entry = (const void *)(entries + at);

			if (before(last, entry->d_name) && (next == 0 || before(entry->d_name, next->d_name)))
				next = entry;
			at += entry->d_reclen;
		}
		if (next == 0)
			break;
		last = next->d_name;
		put("  ");
		put(next->d_name);
		end_line();
		say("    type", next->d_type);
		say("    length", next->d_reclen);
		say("    name length", next->d_namlen);
		say("    padding", next->d_pad0 | next->d_pad1);
		for (uint64_t i = 24 + next->d_namlen; i < next->d_reclen; i++)
			rest |= ((const unsigned char *)next)[i];
		say("    behind the name", rest);
		CHECK("    has an offset", next->d_off != 0);
	}
}

static void
listing(void)
{
	static unsigned char entries[2048];
	static int64_t base;
	struct result result;
	uint64_t directory;

	call2(SYS_mkdir, "l", 0755);
	close_file(open_file("l/one", O_WRONLY | O_CREAT));
	call2(SYS_mkdir, "l/two", 0700);
	call2(SYS_symlink, "one", "l/three");
	call2(SYS_mkfifo, "l/a-rather-long-name", 0600);
	directory = open_file("l", O_RDONLY | O_DIRECTORY);
	memset(entries, 0xa5, sizeof(entries));
	base = 99;
	result = call4(SYS_getdirentries, directory, entries, sizeof(entries), &base);
	show("getdirentries", result);
	say("  base", base);
	if (!result.failed)
		print_entries(entries, result.value);
	result = call4(SYS_getdirentries, directory, entries, sizeof(entries), &base);
	show("getdirentries at the end", result);
	show("lseek(0)", call3(SYS_lseek, directory, 0, SEEK_SET));
	result = call4(SYS_getdirentries, directory, entries, 64, 0);
	show("getdirentries, room for two", result);
	result = call4(SYS_getdirentries, directory, entries, 64, &base);
	show("  and on", result);
	CHECK("  base past them", base != 0);
	call3(SYS_lseek, directory, 0, SEEK_SET);
	show("getdirentries, too little room", call4(SYS_getdirentries, directory, entries, 8, 0));
	show("getdirentries, nowhere", call4(SYS_getdirentries, directory, NOWHERE, 512, 0));
	call3(SYS_lseek, directory, 0, SEEK_SET);
	show("getdirentries, nowhere for the base", call4(SYS_getdirentries, directory, entries, 512, NOWHERE));
	show("getdirentries, too much", call4(SYS_getdirentries, -1, entries, 0x8000000000000000ull, 0));
	show("getdirentries(-1)", call4(SYS_getdirentries, -1, entries, 512, 0));
	show("getdirentries(file)", call4(SYS_getdirentries, 3, entries, 512, 0));
	show("getdirentries(pipe)", call4(SYS_getdirentries, PIPE_IN, entries, 512, 0));
	show("getdirentries(write only)", call4(SYS_getdirentries, 4, entries, 512, 0));
	show("read(dir)", call3(SYS_read, directory, entries, 16));
	close_file(directory);
	call1(SYS_unlink, "l/one");
	call1(SYS_unlink, "l/three");
	call1(SYS_unlink, "l/a-rather-long-name");
	call1(SYS_rmdir, "l/two");
	call1(SYS_rmdir, "l");
}

static void
controls(void)
{
	static uint64_t lock[4];
	uint64_t file = open_file("h", O_RDONLY);

	show("F_DUPFD", call3(SYS_fcntl, file, F_DUPFD, 40));
	show("F_DUPFD_CLOEXEC", call3(SYS_fcntl, file, F_DUPFD_CLOEXEC, 40));
	show("  F_GETFD", call3(SYS_fcntl, 41, F_GETFD, 0));
	show("F_DUPFD_CLOFORK", call3(SYS_fcntl, file, F_DUPFD_CLOFORK, 40));
	show("  F_GETFD", call3(SYS_fcntl, 42, F_GETFD, 0));
	show("F_DUPFD, below none", call3(SYS_fcntl, file, F_DUPFD, -1));
	show("F_DUPFD, too high", call3(SYS_fcntl, file, F_DUPFD, 1 << 30));
	show("F_DUPFD(-1)", call3(SYS_fcntl, -1, F_DUPFD, 0));
	show("F_DUPFD(100)", call3(SYS_fcntl, 100, F_DUPFD, -1));
	show("F_DUP2FD", call3(SYS_fcntl, file, F_DUP2FD, 43));
	show("F_DUP2FD, too high", call3(SYS_fcntl, file, F_DUP2FD, 1 << 30));
	show("F_DUP2FD_CLOEXEC", call3(SYS_fcntl, file, F_DUP2FD_CLOEXEC, 43));
	show("  F_GETFD", call3(SYS_fcntl, 43, F_GETFD, 0));
	show("F_DUP3FD", call3(SYS_fcntl, file, F_DUP3FD | (FD_CLOFORK << F_DUP3FD_SHIFT), 44));
	show("  F_GETFD", call3(SYS_fcntl, 44, F_GETFD, 0));
	show("F_DUP3FD onto itself", call3(SYS_fcntl, file, F_DUP3FD, file));
	show("F_DUP3FD, unknown flag", call3(SYS_fcntl, -1, F_DUP3FD | (2 << F_DUP3FD_SHIFT), 44));
	show("F_SETFD", call3(SYS_fcntl, 44, F_SETFD, -1));
	show("  F_GETFD", call3(SYS_fcntl, 44, F_GETFD, 0));
	show("F_SETFD(-1)", call3(SYS_fcntl, -1, F_SETFD, 0));
	show("F_GETFD(100)", call3(SYS_fcntl, 100, F_GETFD, 0));
	for (int i = 40; i <= 44; i++)
		close_file(i);

	show("F_GETFL(read)", call3(SYS_fcntl, 3, F_GETFL, 0));
	show("F_GETFL(write)", call3(SYS_fcntl, 4, F_GETFL, 0));
	show("F_GETFL(pipe)", call3(SYS_fcntl, PIPE_IN, F_GETFL, 0));
	show("F_SETFL, all", call3(SYS_fcntl, file, F_SETFL, -1 & ~O_ASYNC));
	show("  F_GETFL", call3(SYS_fcntl, file, F_GETFL, 0));
	show("F_SETFL, none", call3(SYS_fcntl, file, F_SETFL, 0));
	show("  F_GETFL", call3(SYS_fcntl, file, F_GETFL, 0));
	show("F_SETFL(pipe, O_NONBLOCK)", call3(SYS_fcntl, PIPE_IN, F_SETFL, O_NONBLOCK));
	show("  F_GETFL", call3(SYS_fcntl, PIPE_IN, F_GETFL, 0));
	show("  read", call3(SYS_read, PIPE_IN, buffer, 1));
	call3(SYS_fcntl, PIPE_IN, F_SETFL, 0);
	{
		uint64_t null = open_file("/dev/null", O_RDWR);

		show("F_SETFL(null, O_ASYNC|O_NONBLOCK)", call3(SYS_fcntl, null, F_SETFL, O_ASYNC | O_NONBLOCK));
		show("  F_GETFL", call3(SYS_fcntl, null, F_GETFL, 0));
		show("F_GETOWN(null)", call3(SYS_fcntl, null, F_GETOWN, 0));
		show("F_SETOWN(null, 0)", call3(SYS_fcntl, null, F_SETOWN, 0));
		close_file(null);
	}
	show("F_GETOWN(pipe)", call3(SYS_fcntl, PIPE_IN, F_GETOWN, 0));
	show("F_SETOWN(pipe, 0)", call3(SYS_fcntl, PIPE_IN, F_SETOWN, 0));
	show("F_GETOWN(file)", call3(SYS_fcntl, file, F_GETOWN, 0));
	show("F_GETFL(-1)", call3(SYS_fcntl, -1, F_GETFL, 0));
	show("F_READAHEAD", call3(SYS_fcntl, file, F_READAHEAD, 100));
	show("F_READAHEAD(pipe)", call3(SYS_fcntl, PIPE_IN, F_READAHEAD, 100));
	show("F_RDAHEAD(dir)", call3(SYS_fcntl, open_file(".", O_RDONLY), F_RDAHEAD, 1));
	close_file(10);
	show("  F_GETFL", call3(SYS_fcntl, file, F_GETFL, 0));
	show("F_READAHEAD, none", call3(SYS_fcntl, file, F_READAHEAD, -1));
	show("  F_GETFL", call3(SYS_fcntl, file, F_GETFL, 0));
	show("F_RDAHEAD", call3(SYS_fcntl, file, F_RDAHEAD, 0));
	show("  F_GETFL", call3(SYS_fcntl, file, F_GETFL, 0));
	show("F_ISUNIONSTACK", call3(SYS_fcntl, file, F_ISUNIONSTACK, 0));
	show("F_ISUNIONSTACK(pipe)", call3(SYS_fcntl, PIPE_IN, F_ISUNIONSTACK, 0));
	show("F_ADD_SEALS", call3(SYS_fcntl, file, F_ADD_SEALS, 0));
	show("F_GET_SEALS", call3(SYS_fcntl, file, F_GET_SEALS, 0));
	show("fcntl, no command", call3(SYS_fcntl, -1, 99, 0));
	show("F_GETLK, nowhere", call3(SYS_fcntl, -1, F_GETLK, NOWHERE));
	show("F_GETLK(-1)", call3(SYS_fcntl, -1, F_GETLK, lock));
	show("F_SETLK(pipe)", call3(SYS_fcntl, PIPE_IN, F_SETLK, lock));
	close_file(file);
}

static void
locks(void)
{
	uint64_t one = open_file("h", O_RDONLY), two = open_file("h", O_RDONLY);

	show("flock(SH)", call2(SYS_flock, one, LOCK_SH));
	show("  another, SH|NB", call2(SYS_flock, two, LOCK_SH | LOCK_NB));
	show("  another, EX|NB", call2(SYS_flock, two, LOCK_EX | LOCK_NB));
	show("  F_GETFL", call3(SYS_fcntl, one, F_GETFL, 0));
	show("flock(UN)", call2(SYS_flock, one, LOCK_UN));
	show("  F_GETFL", call3(SYS_fcntl, one, F_GETFL, 0));
	/* The other's lock would be waited for. */
	show("  the other's UN", call2(SYS_flock, two, LOCK_UN));
	show("flock(EX)", call2(SYS_flock, one, LOCK_EX));
	show("  another, SH|NB", call2(SYS_flock, two, LOCK_SH | LOCK_NB));
	close_file(one);
	show("  after the close", call2(SYS_flock, two, LOCK_EX | LOCK_NB));
	show("flock(nothing)", call2(SYS_flock, two, 0));
	show("flock(NB only)", call2(SYS_flock, two, LOCK_NB));
	show("flock(UN|EX)", call2(SYS_flock, two, LOCK_UN | LOCK_EX));
	show("flock(pipe)", call2(SYS_flock, PIPE_IN, LOCK_SH));
	show("flock(pipe, nothing)", call2(SYS_flock, PIPE_IN, 0));
	show("flock(-1)", call2(SYS_flock, -1, LOCK_SH));
	close_file(two);
}

static void
pipes(void)
{
	static int ends[2];

	show("pipe2", call2(SYS_pipe2, ends, 0));
	say("  one", ends[0]);
	say("  the other", ends[1]);
	close_file(ends[0]);
	close_file(ends[1]);
	show("pipe2, all flags", call2(SYS_pipe2, ends, O_CLOEXEC | O_CLOFORK | O_NONBLOCK));
	show("  F_GETFD", call3(SYS_fcntl, ends[0], F_GETFD, 0));
	show("  F_GETFL", call3(SYS_fcntl, ends[1], F_GETFL, 0));
	close_file(ends[0]);
	close_file(ends[1]);
	show("pipe2, another flag", call2(SYS_pipe2, NOWHERE, O_APPEND));
	show("pipe2, nowhere", call2(SYS_pipe2, NOWHERE, 0));
	show("  nothing stays", call3(SYS_fcntl, 6, F_GETFD, 0));
	show("  nothing stays either", call3(SYS_fcntl, 10, F_GETFD, 0));

	for (int i = 30; i <= 35; i++)
		call2(SYS_dup2, 3, i);
	show("close_range, mark", call3(SYS_close_range, 30, 31, CLOSE_RANGE_CLOEXEC));
	show("  F_GETFD", call3(SYS_fcntl, 30, F_GETFD, 0));
	show("close_range, mark for fork", call3(SYS_close_range, 32, 32, CLOSE_RANGE_CLOFORK));
	show("  F_GETFD", call3(SYS_fcntl, 32, F_GETFD, 0));
	show("close_range", call3(SYS_close_range, 31, 33, 0));
	show("  F_GETFD(31)", call3(SYS_fcntl, 31, F_GETFD, 0));
	show("  F_GETFD(34)", call3(SYS_fcntl, 34, F_GETFD, 0));
	show("close_range, backwards", call3(SYS_close_range, 35, 34, 0));
	show("close_range, unknown flag", call3(SYS_close_range, 0, 0, 1));
	show("close_range, to the end", call3(SYS_close_range, 30, -1, 0));
	show("  F_GETFD(35)", call3(SYS_fcntl, 35, F_GETFD, 0));
}

/* `FD_RESOLVE_BENEATH`: it stays, its copies have it, and paths stay beneath. */
static void
beneath(void)
{
	static struct stat status;
	uint64_t directory, file;

	call2(SYS_mkdir, "b", 0755);
	call2(SYS_mkdir, "b/c", 0755);
	close_file(open_file("b/f", O_WRONLY | O_CREAT));
	directory = open_file("b", O_RDONLY | O_DIRECTORY);
	show("F_SETFD, beneath", call3(SYS_fcntl, directory, F_SETFD, FD_RESOLVE_BENEATH));
	show("F_SETFD, none", call3(SYS_fcntl, directory, F_SETFD, 0));
	show("  F_GETFD", call3(SYS_fcntl, directory, F_GETFD, 0));
	show("  of a copy", call3(SYS_fcntl, directory, F_DUPFD, 40));
	show("  F_GETFD", call3(SYS_fcntl, 40, F_GETFD, 0));
	close_file(40);
	show("openat(f)", call4(SYS_openat, directory, "f", O_RDONLY, 0));
	show("  F_GETFD", call3(SYS_fcntl, 10, F_GETFD, 0));
	close_file(10);
	show("openat(.., )", call4(SYS_openat, directory, "../h", O_RDONLY, 0));
	show("openat(absolute)", call4(SYS_openat, directory, "/dev/null", O_RDONLY, 0));
	show("openat(c/..)", call4(SYS_openat, directory, "c/..", O_RDONLY, 0));
	show("  F_GETFD", call3(SYS_fcntl, 10, F_GETFD, 0));
	close_file(10);
	show("fstatat(..)", call4(SYS_fstatat, directory, "..", &status, 0));
	show("renameat of a directory", call4(SYS_renameat, directory, "c", directory, "e"));
	show("renameat of a file", call4(SYS_renameat, directory, "f", directory, "g"));
	show("fchdir", call1(SYS_fchdir, directory));
	show("fchroot", call1(SYS_fchroot, directory));
	file = open_file("b/g", O_RDONLY);
	close_file(file);
	close_file(directory);
	call1(SYS_unlink, "b/g");
	call1(SYS_unlink, "b/f");
	call1(SYS_rmdir, "b/c");
	call1(SYS_rmdir, "b/e");
	call1(SYS_rmdir, "b");
}

static void
words_of(const char *what, const uint32_t *words, int count)
{
	put(what);
	put(":");
	for (int i = 0; i < count; i++) {
		put(" ");
		put_number(words[i]);
	}
	end_line();
}

static void
generic(void)
{
	static int number;
	uint64_t file = open_file("h", O_RDONLY);
	uint64_t null = open_file("/dev/null", O_RDWR);

	show("FIOCLEX", call3(SYS_ioctl, file, FIOCLEX, 0));
	show("  F_GETFD", call3(SYS_fcntl, file, F_GETFD, 0));
	show("FIONCLEX", call3(SYS_ioctl, file, FIONCLEX, 0));
	show("  F_GETFD", call3(SYS_fcntl, file, F_GETFD, 0));
	number = 1;
	show("FIONBIO", call3(SYS_ioctl, file, FIONBIO, &number));
	show("  F_GETFL", call3(SYS_fcntl, file, F_GETFL, 0));
	number = 0;
	show("FIONBIO off", call3(SYS_ioctl, file, FIONBIO, &number));
	number = 1;
	show("FIOASYNC(null)", call3(SYS_ioctl, null, FIOASYNC, &number));
	show("FIONBIO(null)", call3(SYS_ioctl, null, FIONBIO, &number));
	call3(SYS_lseek, file, 3, SEEK_SET);
	number = -1;
	show("FIONREAD(file)", call3(SYS_ioctl, file, FIONREAD, &number));
	say("  it", (uint32_t)number);
	call3(SYS_write, PIPE_OUT, "xyz", 3);
	show("FIONREAD(pipe)", call3(SYS_ioctl, PIPE_IN, FIONREAD, &number));
	say("  it", (uint32_t)number);
	show("FIONREAD(pipe's write end)", call3(SYS_ioctl, PIPE_OUT, FIONREAD, &number));
	say("  it", (uint32_t)number);
	call3(SYS_read, PIPE_IN, buffer, 3);
	show("FIONREAD(null)", call3(SYS_ioctl, null, FIONREAD, &number));
	number = -1;
	show("FIODTYPE(null)", call3(SYS_ioctl, null, FIODTYPE, &number));
	say("  it", (uint32_t)number);
	show("FIODTYPE(file)", call3(SYS_ioctl, file, FIODTYPE, &number));
	show("TIOCGETA(file)", call3(SYS_ioctl, file, TIOCGETA, buffer));
	show("TIOCGETA(null)", call3(SYS_ioctl, null, TIOCGETA, buffer));
	show("TIOCGETA(pipe)", call3(SYS_ioctl, PIPE_IN, TIOCGETA, buffer));
	show("TIOCGPGRP(file)", call3(SYS_ioctl, file, TIOCGPGRP, &number));
	show("ioctl(-1)", call3(SYS_ioctl, -1, FIOCLEX, 0));
	show("ioctl(-1), nowhere to copy in", call3(SYS_ioctl, -1, FIONBIO, NOWHERE));
	show("ioctl(-1), nowhere to copy out", call3(SYS_ioctl, -1, FIONREAD, NOWHERE));
	show("FIONREAD, nowhere", call3(SYS_ioctl, file, FIONREAD, NOWHERE));
	show("ioctl, no direction", call3(SYS_ioctl, -1, 0x1234, 0));
	show("ioctl, in of nothing", call3(SYS_ioctl, -1, 0x80007401, 0));
	show("ioctl, out of nothing", call3(SYS_ioctl, -1, 0x40007401, 0));
	show("ioctl, void of eight", call3(SYS_ioctl, -1, 0x20087401, 0));
	show("ioctl, high bits", call3(SYS_ioctl, file, 0x500000000ull | FIOCLEX, 0));
	close_file(null);
	close_file(file);
}

static void
terminal(void)
{
	static uint32_t saved[11], set[11], got[11];
	static uint16_t window[4], old_window[4];
	static int number;
	uint64_t file = open_file("/dev/ttyu0", O_RDWR | O_NONBLOCK | O_NOCTTY);

	show("TIOCGETA", call3(SYS_ioctl, file, TIOCGETA, saved));
	call3(SYS_ioctl, file, TIOCGWINSZ, old_window);
	/* Settings of our own, so that the machine's do not show. */
	set[0] = 0x2b02, set[1] = 0x3, set[2] = 0x4b00, set[3] = 0x5cb;
	for (int i = 0; i < 5; i++)
		set[4 + i] = 0x01020304 * (i + 1);
	set[9] = 9600, set[10] = 9600;
	show("TIOCSETA", call3(SYS_ioctl, file, TIOCSETA, set));
	show("TIOCGETA", call3(SYS_ioctl, file, TIOCGETA, got));
	words_of("  it", got, 11);
	set[9] = 0, set[10] = 19200;
	show("TIOCSETAW, no input speed", call3(SYS_ioctl, file, TIOCSETAW, set));
	call3(SYS_ioctl, file, TIOCGETA, got);
	words_of("  speeds", got + 9, 2);
	set[9] = 9600, set[10] = 9600;
	show("TIOCSETAF", call3(SYS_ioctl, file, TIOCSETAF, set));
	show("TIOCSETA, nowhere", call3(SYS_ioctl, file, TIOCSETA, NOWHERE));
	show("TIOCGETA, nowhere", call3(SYS_ioctl, file, TIOCGETA, NOWHERE));
	window[0] = 25, window[1] = 80, window[2] = 640, window[3] = 400;
	show("TIOCSWINSZ", call3(SYS_ioctl, file, TIOCSWINSZ, window));
	memset(window, 0, sizeof(window));
	show("TIOCGWINSZ", call3(SYS_ioctl, file, TIOCGWINSZ, window));
	say("  rows", window[0]);
	say("  columns", window[1]);
	say("  width", window[2]);
	say("  height", window[3]);
	number = -1;
	show("TIOCGETD", call3(SYS_ioctl, file, TIOCGETD, &number));
	say("  it", (uint32_t)number);
	number = -1;
	show("FIODTYPE", call3(SYS_ioctl, file, FIODTYPE, &number));
	say("  it", (uint32_t)number);
	number = -1;
	show("FIONREAD", call3(SYS_ioctl, file, FIONREAD, &number));
	say("  it", (uint32_t)number);
	show("TIOCOUTQ", call3(SYS_ioctl, file, TIOCOUTQ, &number));
	show("FIONWRITE", call3(SYS_ioctl, file, FIONWRITE, &number));
	show("FIOGETOWN", call3(SYS_ioctl, file, FIOGETOWN, &number));
	number = 1;
	show("FIONBIO", call3(SYS_ioctl, file, FIONBIO, &number));
	show("FIOASYNC off", call3(SYS_fcntl, file, F_SETFL, O_NONBLOCK));
	show("TIOCEXCL", call3(SYS_ioctl, file, TIOCEXCL, 0));
	show("TIOCNXCL", call3(SYS_ioctl, file, TIOCNXCL, 0));
	show("TIOCSTOP", call3(SYS_ioctl, file, TIOCSTOP, 0));
	show("TIOCSTART", call3(SYS_ioctl, file, TIOCSTART, 0));
	number = 0;
	show("TIOCFLUSH", call3(SYS_ioctl, file, TIOCFLUSH, &number));
	show("TIOCDRAIN", call3(SYS_ioctl, file, TIOCDRAIN, 0));
	show("an unknown one", call3(SYS_ioctl, file, 0x20007401, 0));
	call3(SYS_ioctl, file, TIOCSWINSZ, old_window);
	show("restore", call3(SYS_ioctl, file, TIOCSETA, saved));
	show("fpathconf(MAX_CANON)", call2(SYS_fpathconf, file, _PC_MAX_CANON));
	show("fpathconf(VDISABLE)", call2(SYS_fpathconf, file, _PC_VDISABLE));
	close_file(file);
}

static void
rights(uint64_t file, uint64_t rights_word, uint64_t second)
{
	static uint64_t words[2];

	words[0] = rights_word, words[1] = second;
	show("cap_rights_limit", call2(SYS_cap_rights_limit, file, words));
}

static void
capabilities(void)
{
	static uint64_t words[2];
	static uint64_t codes[4];
	static uint32_t commands;
	static struct stat status;
	uint64_t file = open_file("h", O_RDWR);
	uint64_t directory;

	show("__cap_rights_get", call3(SYS___cap_rights_get, 0, file, words));
	say("  first", words[0]);
	say("  second", words[1]);
	show("__cap_rights_get, another version", call3(SYS___cap_rights_get, 1, -1, NOWHERE));
	show("__cap_rights_get(-1)", call3(SYS___cap_rights_get, 0, -1, NOWHERE));
	show("__cap_rights_get, nowhere", call3(SYS___cap_rights_get, 0, file, NOWHERE));
	show("cap_ioctls_get", call3(SYS_cap_ioctls_get, file, codes, 4));
	show("cap_fcntls_get", call2(SYS_cap_fcntls_get, file, &commands));
	say("  it", commands);

	words[0] = 1ull << 62;
	show("cap_rights_limit, another version", call2(SYS_cap_rights_limit, -1, words));
	words[0] = 0, words[1] = 0;
	show("cap_rights_limit, no marks", call2(SYS_cap_rights_limit, -1, words));
	show("cap_rights_limit, nowhere", call2(SYS_cap_rights_limit, -1, NOWHERE));
	rights(-1, 1ull << 57, 1ull << 58);
	/* Read, ioctl and fcntl. */
	rights(file, (1ull << 57) | CAP_READ | CAP_FCNTL | CAP_IOCTL, 1ull << 58);
	show("  read", call3(SYS_read, file, buffer, 1));
	show("  write", call3(SYS_write, file, "x", 1));
	show("  lseek", call3(SYS_lseek, file, 0, SEEK_SET));
	show("  fstat", call2(SYS_fstat, file, &status));
	show("  flock", call2(SYS_flock, file, LOCK_SH));
	show("  fsync", call1(SYS_fsync, file));
	show("  fchmod", call2(SYS_fchmod, file, 0));
	show("  F_GETFD", call3(SYS_fcntl, file, F_GETFD, 0));
	rights(file, ~0ull >> 7 | 1ull << 57, 1ull << 58);

	show("cap_fcntls_limit, no command", call2(SYS_cap_fcntls_limit, -1, 1));
	show("cap_fcntls_limit(-1)", call2(SYS_cap_fcntls_limit, -1, CAP_FCNTL_GETFL));
	show("cap_fcntls_limit", call2(SYS_cap_fcntls_limit, file, CAP_FCNTL_GETFL));
	show("  F_GETFL", call3(SYS_fcntl, file, F_GETFL, 0));
	show("  F_SETFL", call3(SYS_fcntl, file, F_SETFL, 0));
	show("  more again", call2(SYS_cap_fcntls_limit, file, CAP_FCNTL_ALL));
	show("cap_fcntls_get, nowhere", call2(SYS_cap_fcntls_get, file, NOWHERE));
	call2(SYS_cap_fcntls_get, file, &commands);
	say("  it", commands);

	codes[0] = FIOCLEX, codes[1] = FIONREAD;
	show("cap_ioctls_limit, too many", call3(SYS_cap_ioctls_limit, -1, NOWHERE, 257));
	show("cap_ioctls_limit, nowhere", call3(SYS_cap_ioctls_limit, -1, NOWHERE, 1));
	show("cap_ioctls_limit(-1)", call3(SYS_cap_ioctls_limit, -1, codes, 2));
	show("cap_ioctls_limit", call3(SYS_cap_ioctls_limit, file, codes, 2));
	show("  FIOCLEX", call3(SYS_ioctl, file, FIOCLEX, 0));
	show("  FIONCLEX", call3(SYS_ioctl, file, FIONCLEX, 0));
	memset(codes, 0, sizeof(codes));
	show("cap_ioctls_get, room for one", call3(SYS_cap_ioctls_get, file, codes, 1));
	say("  one", codes[0]);
	say("  two", codes[1]);
	show("cap_ioctls_get, no room", call3(SYS_cap_ioctls_get, file, 0, 0));
	show("cap_ioctls_get, nowhere", call3(SYS_cap_ioctls_get, file, NOWHERE, 4));
	show("cap_ioctls_get(-1)", call3(SYS_cap_ioctls_get, -1, codes, 4));
	close_file(file);

	/* What a directory's descriptor allows goes with what is opened from it. */
	directory = open_file(".", O_RDONLY);
	rights(directory, (1ull << 57) | CAP_READ | CAP_LOOKUP | CAP_FSTAT | CAP_FCNTL, 1ull << 58);
	show("openat from a limited one", call4(SYS_openat, directory, "h", O_RDONLY, 0));
	call3(SYS___cap_rights_get, 0, 10, words);
	say("  first", words[0]);
	say("  second", words[1]);
	close_file(10);
	show("openat, more than it has", call4(SYS_openat, directory, "h", O_RDWR, 0));
	show("openat, ..", call4(SYS_openat, directory, "..", O_RDONLY, 0));
	show("openat, absolute", call4(SYS_openat, directory, "/dev/null", O_RDONLY, 0));
	show("fstatat from it", call4(SYS_fstatat, directory, "h", &status, 0));
	show("mkdirat from it", call3(SYS_mkdirat, directory, "no", 0700));
	show("unlinkat from it", call3(SYS_unlinkat, directory, "h", 0));
	close_file(directory);
}

/*
 * `chroot` that succeeds, which there is no way back from: the last of these tests. What it
 * makes stays.
 */
static void
jail(void)
{
	static char path[64];
	static struct stat inside, above;
	uint64_t directory;

	call2(SYS_mkdir, "j", 0755);
	call2(SYS_mkdir, "j/k", 0755);
	/*
	 * With no directory open: our test's process stands in a root of its own, so that
	 * it is in a `chroot` from the start.
	 */
	show("close_range(10)", call3(SYS_close_range, 10, ~0U, 0));
	show("chdir(j)", call1(SYS_chdir, "j"));
	show("chroot(.)", call1(SYS_chroot, "."));
	show("__getcwd", call2(SYS___getcwd, path, sizeof(path)));
	print_bytes("  bytes", path, 2);
	show("stat(/k)", call4(SYS_fstatat, AT_FDCWD, "/k", &inside, 0));
	show("stat(/)", call4(SYS_fstatat, AT_FDCWD, "/", &inside, 0));
	show("stat(/..)", call4(SYS_fstatat, AT_FDCWD, "/..", &above, 0));
	CHECK("  no way up", inside.st_ino == above.st_ino);
	show("stat(../..)", call4(SYS_fstatat, AT_FDCWD, "../..", &above, 0));
	CHECK("  no way up", inside.st_ino == above.st_ino);
	show("open(/dev/null)", call3(SYS_open, "/dev/null", O_RDONLY, 0));
	directory = open_file("/", O_RDONLY);
	show("chroot again, a directory open", call1(SYS_chroot, "/k"));
	close_file(directory);
	show("chroot again", call1(SYS_chroot, "/k"));
}

void
test_handles(void)
{
	page("../out.4");
	close_file(open_file("h", O_WRONLY | O_CREAT));
	positions();
	listing();
	controls();
	locks();
	pipes();
	beneath();
	generic();
	terminal();
	capabilities();
	call1(SYS_unlink, "h");
	/* Nothing of the tests stays. */
	show("chdir(..)", call1(SYS_chdir, ".."));
	show("rmdir(t)", call1(SYS_rmdir, "t"));
	jail();
}

/* In capability mode, which `test_capability_mode` has entered. */
void
test_files_in_capability_mode(void)
{
	static struct stat status;
	static char path[64];

	show("open", call3(SYS_open, "in", O_RDONLY, 0));
	show("openat(AT_FDCWD)", call4(SYS_openat, AT_FDCWD, "in", O_RDONLY, 0));
	show("fstatat(AT_FDCWD)", call4(SYS_fstatat, AT_FDCWD, "in", &status, 0));
	show("fstat", call2(SYS_fstat, 3, &status));
	show("chdir", call1(SYS_chdir, "."));
	show("fchdir", call1(SYS_fchdir, 3));
	show("__getcwd", call2(SYS___getcwd, path, sizeof(path)));
	show("unlink", call1(SYS_unlink, "in"));
	show("statfs", call2(SYS_statfs, ".", &status));
	show("getfsstat", call3(SYS_getfsstat, 0, 0, MNT_WAIT));
	show("chroot", call1(SYS_chroot, "."));
	show("sync", call0(SYS_sync));
	show("lseek", call3(SYS_lseek, 3, 0, SEEK_CUR));
	show("close_range", call3(SYS_close_range, 60, 61, 0));
}
