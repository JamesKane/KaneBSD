/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it runs on stock FreeBSD, for which we have no Swift.
 *
 * Paths: `open`, looking at files, names, and where a process stands.
 */
#include "fs.h"

static char buffer[64];
static char long_name[300];
static char long_path[1100];

void
page(const char *path)
{
	struct result result = call4(SYS_openat, AT_FDCWD, path, O_WRONLY | O_CREAT | O_TRUNC, 0644);

	call2(SYS_dup2, result.value, 1);
	call1(SYS_close, result.value);
}

int pipe_ends[2];

void
make_pipe(void)
{
	show("a pipe", call2(SYS_pipe2, pipe_ends, 0));
}

void
print_bytes(const char *what, const void *at, uint64_t length)
{
	const unsigned char *bytes = at;

	put(what);
	put(":");
	for (uint64_t i = 0; i < length && i < 80; i++) {
		char two[4] = { ' ', "0123456789abcdef"[bytes[i] >> 4], "0123456789abcdef"[bytes[i] & 15], 0 };
		put(two);
	}
	end_line();
}

uint64_t
open_file(const char *path, int flags)
{
	struct result result = call3(SYS_openat, AT_FDCWD, path, flags);

	if (result.failed) {
		put("cannot open ");
		put(path);
		show("", result);
		return (-1);
	}
	return (result.value);
}

void
close_file(uint64_t file)
{
	(void)call1(SYS_close, file);
}

void
print_status(const struct stat *status)
{
	say("  mode", status->st_mode);
	say("  links", status->st_nlink);
	say("  owner", status->st_uid);
	say("  group", status->st_gid);
	say("  flags", status->st_flags);
	if (!S_ISDIR(status->st_mode)) {
		say("  size", status->st_size);
		say("  blocks", status->st_blocks);
	}
	say("  block size", status->st_blksize);
}

void
show_status(const char *what, const char *path, int flags)
{
	static struct stat status;
	struct result result;

	memset(&status, 0xa5, sizeof(status));
	result = call4(SYS_fstatat, AT_FDCWD, path, &status, flags);
	show(what, result);
	if (!result.failed)
		print_status(&status);
}

static void
opening(void)
{
	uint64_t file, directory;

	show("open(new, O_CREAT|O_EXCL)", call3(SYS_open, "a", O_CREAT | O_EXCL | O_WRONLY, 07777));
	close_file(10);
	show_status("  it", "a", 0);
	show("open(there, O_CREAT|O_EXCL)", call3(SYS_open, "a", O_CREAT | O_EXCL | O_WRONLY, 0600));
	show("open(missing)", call3(SYS_open, "none", O_RDONLY, 0));
	show("open(\"\")", call3(SYS_open, "", O_RDONLY, 0));
	show("open(nowhere)", call3(SYS_open, NOWHERE, O_RDONLY, 0));
	show("open(kernel's)", call3(SYS_open, KERNELS, O_RDONLY, 0));
	show("open(a/x)", call3(SYS_open, "a/x", O_RDONLY, 0));
	show("open(a/)", call3(SYS_open, "a/", O_RDONLY, 0));
	show("open, three accesses", call3(SYS_open, "a", 3, 0));
	show("open, three accesses, nowhere", call3(SYS_open, NOWHERE, 3, 0));
	show("open(O_EXEC|O_WRONLY)", call3(SYS_open, "a", O_EXEC | O_WRONLY, 0));
	show("open(dir, O_WRONLY)", call3(SYS_open, ".", O_WRONLY, 0));
	show("open(dir, O_TRUNC)", call3(SYS_open, ".", O_RDONLY | O_TRUNC, 0));
	show("open(file, O_DIRECTORY)", call3(SYS_open, "a", O_DIRECTORY, 0));
	show("open(O_CREAT|O_DIRECTORY)", call3(SYS_open, "new", O_CREAT | O_DIRECTORY, 0600));
	show("open(long name)", call3(SYS_open, long_name, O_RDONLY, 0));
	show("open(long name, O_CREAT)", call3(SYS_open, long_name, O_CREAT, 0600));
	show("open(long path)", call3(SYS_open, long_path, O_RDONLY, 0));
	show("open, lowest free", call3(SYS_open, "a", O_RDONLY, 0));
	show("its flags", call3(SYS_fcntl, 6, F_GETFD, 0));
	close_file(6);
	close_file(10);
	/* Every bit of the flags, one at a time, on a directory that is there. */
	for (int bit = 2; bit < 32; bit++) {
		struct result result;

		/* `O_PATH` is not built. */
		if ((1u << bit) == O_PATH)
			continue;
		result = call3(SYS_open, ".", 1u << bit, 0);
		put("open(., bit ");
		put_number(bit);
		put(")");
		show("", result);
		if (!result.failed) {
			show("  F_GETFD", call3(SYS_fcntl, result.value, F_GETFD, 0));
			show("  F_GETFL", call3(SYS_fcntl, result.value, F_GETFL, 0));
			close_file(result.value);
		}
	}
	show("open(O_CLOEXEC|O_CLOFORK)", call3(SYS_open, "a", O_CLOEXEC | O_CLOFORK, 0));
	show("  F_GETFD", call3(SYS_fcntl, 6, F_GETFD, 0));
	close_file(6);

	directory = open_file(".", O_RDONLY | O_DIRECTORY);
	show("openat(dir, a)", call4(SYS_openat, directory, "a", O_RDONLY, 0));
	close_file(10);
	show("openat(-1, a)", call4(SYS_openat, -1, "a", O_RDONLY, 0));
	show("openat(100, nowhere)", call4(SYS_openat, 100, NOWHERE, O_RDONLY, 0));
	show("openat(-1, /dev/null)", call4(SYS_openat, -1, "/dev/null", O_RDONLY, 0));
	close_file(10);
	show("openat(file, x)", call4(SYS_openat, 3, "x", O_RDONLY, 0));
	show("openat(pipe, x)", call4(SYS_openat, PIPE_IN, "x", O_RDONLY, 0));
	show("openat(file, \"\")", call4(SYS_openat, 3, "", O_RDONLY, 0));
	show("openat(file, \"\", O_EMPTY_PATH)", call4(SYS_openat, 3, "", O_EMPTY_PATH, 0));
	close_file(10);
	show("openat(pipe, \"\", O_EMPTY_PATH)", call4(SYS_openat, PIPE_IN, "", O_EMPTY_PATH, 0));
	show("openat(dir, /, beneath)", call4(SYS_openat, directory, "/", O_RESOLVE_BENEATH, 0));
	show("openat(dir, .., beneath)", call4(SYS_openat, directory, "..", O_RESOLVE_BENEATH, 0));
	close_file(directory);

	/* The other devices and the descriptors again. */
	file = open_file("/dev/fd/3", O_RDONLY);
	show("read of /dev/fd/3", call3(SYS_read, file, buffer, 3));
	close_file(file);
	show("open(/dev/fd/3, O_WRONLY)", call3(SYS_open, "/dev/fd/3", O_WRONLY, 0));
	show("open(/dev/fd/100)", call3(SYS_open, "/dev/fd/100", O_RDONLY, 0));
	show("open(/dev/null, O_RDWR)", call3(SYS_open, "/dev/null", O_RDWR, 0));
	show("  write", call3(SYS_write, 6, "abc", 3));
	show("  read", call3(SYS_read, 6, buffer, 3));
	close_file(6);
	show("open(/dev/zero)", call3(SYS_open, "/dev/zero", O_RDONLY, 0));
	memset(buffer, 7, sizeof(buffer));
	show("  read", call3(SYS_read, 6, buffer, 4));
	print_bytes("  bytes", buffer, 5);
	close_file(6);

	/* Locks at the open. */
	show("open(O_EXLOCK)", call3(SYS_open, "a", O_EXLOCK, 0));
	show("  F_GETFL", call3(SYS_fcntl, 6, F_GETFL, 0));
	show("open(O_SHLOCK|O_NONBLOCK)", call3(SYS_open, "a", O_SHLOCK | O_NONBLOCK, 0));
	close_file(6);
	show("open(O_SHLOCK|O_NONBLOCK)", call3(SYS_open, "a", O_SHLOCK | O_NONBLOCK, 0));
	close_file(6);
}

static void
looking(void)
{
	static struct stat status, other;
	static const int modes[] = { F_OK, R_OK, W_OK, X_OK, R_OK | W_OK, 8, -1 };

	show_status("fstatat(.)", ".", 0);
	show_status("fstatat(missing)", "none", 0);
	show_status("fstatat(/dev/null)", "/dev/null", 0);
	show("fstatat, unknown flag", call4(SYS_fstatat, AT_FDCWD, "a", &status, 0x1));
	show("fstatat, unknown flag, nowhere", call4(SYS_fstatat, AT_FDCWD, NOWHERE, &status, 0x400));
	show("fstatat, nowhere for it", call4(SYS_fstatat, AT_FDCWD, "a", NOWHERE, 0));
	show("fstatat(-1)", call4(SYS_fstatat, -1, "a", &status, 0));
	show("fstatat(file, \"\", EMPTY)", call4(SYS_fstatat, 3, "", &status, AT_EMPTY_PATH));
	say("  size", status.st_size);
	show("fstatat(pipe, \"\", EMPTY)", call4(SYS_fstatat, PIPE_IN, "", &status, AT_EMPTY_PATH));
	say("  mode", status.st_mode);
	show("fstatat(file, \"\")", call4(SYS_fstatat, 3, "", &status, 0));

	memset(&status, 0xa5, sizeof(status));
	show("fstat(3)", call2(SYS_fstat, 3, &status));
	print_status(&status);
	say("  device of none", status.st_rdev);
	say("  padding", status.st_padding1);
	say("  spare", status.st_filerev);
	{
		uint64_t all = 0;

		for (int i = 0; i < 9; i++)
			all |= status.st_spare[i];
		say("  spares", all);
	}
	show("fstat(4)", call2(SYS_fstat, 4, &other));
	CHECK("  same filesystem", status.st_dev == other.st_dev);
	CHECK("  other file", status.st_ino != other.st_ino);
	show("fstat(5)", call2(SYS_fstat, 5, &status));
	CHECK("  same file", status.st_ino == other.st_ino);
	/* The root of a mount says so. */
	{
		uint64_t device = open_file("/dev", O_RDONLY | O_DIRECTORY);

		show("fstat(/dev)", call2(SYS_fstat, device, &other));
		say("  flags of the system", other.st_bsdflags);
		close_file(device);
	}
	show("fstatat(/dev)", call4(SYS_fstatat, AT_FDCWD, "/dev", &other, 0));
	say("  flags of the system", other.st_bsdflags);
	say("  and of a file in a mount", status.st_bsdflags);
	show("fstat(-1)", call2(SYS_fstat, -1, &status));
	show("fstat(100, nowhere)", call2(SYS_fstat, 100, NOWHERE));
	show("fstat(3, nowhere)", call2(SYS_fstat, 3, NOWHERE));
	memset(&status, 0xa5, sizeof(status));
	show("fstat(pipe)", call2(SYS_fstat, PIPE_IN, &status));
	print_status(&status);
	say("  device of none", status.st_rdev);
	show("fstat(pipe's other end)", call2(SYS_fstat, PIPE_OUT, &status));
	say("  mode", status.st_mode);

	for (unsigned i = 0; i < sizeof(modes) / sizeof(modes[0]); i++) {
		put("access of ");
		put_number(modes[i]);
		show("", call2(SYS_access, "a", modes[i]));
		show("  eaccess", call2(SYS_eaccess, "a", modes[i]));
		show("  faccessat", call4(SYS_faccessat, AT_FDCWD, "a", modes[i], 0));
	}
	show("access(missing)", call2(SYS_access, "none", F_OK));
	show("access(missing, bad mode)", call2(SYS_access, "none", 8));
	show("access(nowhere)", call2(SYS_access, NOWHERE, F_OK));
	show("faccessat, unknown flag", call4(SYS_faccessat, AT_FDCWD, "a", 8, 0x1));
	show("faccessat(AT_EACCESS)", call4(SYS_faccessat, AT_FDCWD, "a", R_OK, AT_EACCESS));
	show("faccessat(-1)", call4(SYS_faccessat, -1, "a", R_OK, 0));
}

static void
names(void)
{
	static struct stat one, other;
	uint64_t file, directory;

	show("mkdir", call2(SYS_mkdir, "d", 07777));
	show_status("  it", "d", 0);
	show("mkdir again", call2(SYS_mkdir, "d", 0700));
	show("mkdir(d/)", call2(SYS_mkdir, "d/e/", 0700));
	show("mkdir(.)", call2(SYS_mkdir, ".", 0700));
	show("mkdir(missing/x)", call2(SYS_mkdir, "none/x", 0700));
	show("mkdir(nowhere)", call2(SYS_mkdir, NOWHERE, 0700));
	show("mkdir(long name)", call2(SYS_mkdir, long_name, 0700));
	show("mkdirat(-1)", call3(SYS_mkdirat, -1, "x", 0700));
	directory = open_file("d", O_RDONLY | O_DIRECTORY);
	show("mkdirat(dir)", call3(SYS_mkdirat, directory, "f", 0750));
	show_status("  it", "d/f", 0);

	show("symlink", call2(SYS_symlink, "../a", "d/s"));
	show_status("  followed", "d/s", 0);
	show_status("  itself", "d/s", AT_SYMLINK_NOFOLLOW);
	show("symlink again", call2(SYS_symlink, "x", "d/s"));
	show("symlink(nowhere, x)", call2(SYS_symlink, NOWHERE, "x"));
	show("symlink(x, nowhere)", call2(SYS_symlink, "x", NOWHERE));
	show("symlink(\"\", x)", call2(SYS_symlink, "", "empty"));
	show("symlink(long path)", call2(SYS_symlink, long_path, "x"));
	show("symlinkat", call3(SYS_symlinkat, "loop", directory, "loop"));
	show("open(a loop)", call3(SYS_open, "d/loop", O_RDONLY, 0));
	show("open(a link, O_NOFOLLOW)", call3(SYS_open, "d/s", O_NOFOLLOW, 0));

	memset(buffer, 0, sizeof(buffer));
	show("readlink", call3(SYS_readlink, "d/s", buffer, sizeof(buffer)));
	print_bytes("  bytes", buffer, 6);
	show("readlink, short", call3(SYS_readlink, "d/s", buffer, 2));
	show("readlink, no room", call3(SYS_readlink, "d/s", buffer, 0));
	show("readlink, too much", call3(SYS_readlink, NOWHERE, buffer, 0x8000000000000000ull));
	show("readlink(file)", call3(SYS_readlink, "a", buffer, sizeof(buffer)));
	show("readlink(dir)", call3(SYS_readlink, "d", buffer, sizeof(buffer)));
	show("readlink, nowhere", call3(SYS_readlink, "d/s", NOWHERE, 8));
	show("readlinkat", call4(SYS_readlinkat, directory, "s", buffer, sizeof(buffer)));
	show("link", call2(SYS_link, "a", "d/a2"));
	call4(SYS_fstatat, AT_FDCWD, "a", &one, 0);
	call4(SYS_fstatat, AT_FDCWD, "d/a2", &other, 0);
	CHECK("  one file", one.st_ino == other.st_ino);
	say("  links", one.st_nlink);
	show("link again", call2(SYS_link, "a", "d/a2"));
	show("link(dir)", call2(SYS_link, "d", "d2"));
	show("link(missing)", call2(SYS_link, "none", "d2"));
	show("link(a, nowhere)", call2(SYS_link, "a", NOWHERE));
	show("link of a link", call2(SYS_link, "d/s", "d/a3"));
	show_status("  it", "d/a3", AT_SYMLINK_NOFOLLOW);
	show("linkat of a link", call5(SYS_linkat, AT_FDCWD, "d/s", AT_FDCWD, "d/s2", 0));
	show_status("  it", "d/s2", AT_SYMLINK_NOFOLLOW);
	show("linkat, unknown flag", call5(SYS_linkat, AT_FDCWD, NOWHERE, AT_FDCWD, "x", AT_SYMLINK_NOFOLLOW));
	show("linkat(-1)", call5(SYS_linkat, -1, "a", AT_FDCWD, "x", 0));

	show("rename", call2(SYS_rename, "d/a3", "d/a4"));
	show("rename(missing)", call2(SYS_rename, "d/a3", "x"));
	show("rename(dir into itself)", call2(SYS_rename, "d", "d/f/g"));
	show("rename(file over dir)", call2(SYS_rename, "a", "d/f"));
	show("rename(dir over file)", call2(SYS_rename, "d/f", "a"));
	show("rename(.)", call2(SYS_rename, ".", "x"));
	show("rename(nowhere, x)", call2(SYS_rename, NOWHERE, "x"));
	show("rename(a, nowhere)", call2(SYS_rename, "a", NOWHERE));
	show("renameat", call4(SYS_renameat, directory, "a4", directory, "a5"));
	show("renameat2, noreplace", call5(SYS_renameat2, directory, "a5", directory, "a2", 1));
	show("renameat2, unknown flag", call5(SYS_renameat2, -1, NOWHERE, -1, NOWHERE, 4));
	show("renameat2, both", call5(SYS_renameat2, -1, NOWHERE, -1, NOWHERE, 3));

	show("mkfifo", call2(SYS_mkfifo, "d/p", 0666));
	show_status("  it", "d/p", 0);
	show("mkfifoat again", call3(SYS_mkfifoat, directory, "p", 0666));
	show("mknodat(fifo)", call4(SYS_mknodat, directory, "p2", S_IFIFO | 0600, 0));
	show("mknodat(fifo, a device)", call4(SYS_mknodat, directory, "p3", S_IFIFO | 0600, 5));
	show("mknodat(a file)", call4(SYS_mknodat, AT_FDCWD, NOWHERE, S_IFREG | 0600, 0));
	show("mknodat(a socket)", call4(SYS_mknodat, AT_FDCWD, "x", S_IFSOCK | 0600, 0));

	show("unlink(dir)", call1(SYS_unlink, "d/f"));
	show("rmdir(file)", call1(SYS_rmdir, "d/a5"));
	show("rmdir(not empty)", call1(SYS_rmdir, "d"));
	show("rmdir(.)", call1(SYS_rmdir, "d/."));
	show("unlink(missing)", call1(SYS_unlink, "none"));
	show("unlink(nowhere)", call1(SYS_unlink, NOWHERE));
	show("unlinkat, unknown flag", call3(SYS_unlinkat, AT_FDCWD, NOWHERE, AT_SYMLINK_NOFOLLOW));
	show("unlinkat(-1)", call3(SYS_unlinkat, -1, "a", 0));
	file = open_file("d/a5", O_RDONLY);
	show("funlinkat, another file", call4(SYS_funlinkat, directory, "a2", file, 0));
	show("funlinkat(100)", call4(SYS_funlinkat, directory, NOWHERE, 100, 0));
	show("funlinkat", call4(SYS_funlinkat, directory, "a5", file, 0));
	close_file(file);
	show("funlinkat, no file", call4(SYS_funlinkat, directory, "a2", FD_NONE, 0));
	show("unlinkat(AT_REMOVEDIR)", call3(SYS_unlinkat, directory, "f", AT_REMOVEDIR));
	show("unlink", call1(SYS_unlink, "d/s"));
	call1(SYS_unlink, "d/s2");
	call1(SYS_unlink, "d/loop");
	call1(SYS_unlink, "d/p");
	call1(SYS_unlink, "d/p2");
	call1(SYS_unlink, "empty");
	close_file(directory);
	show("rmdir", call1(SYS_rmdir, "d"));
}

static void
standing(void)
{
	static char path[1024];
	uint64_t here, file;

	here = open_file(".", O_RDONLY | O_DIRECTORY);
	show("chdir(missing)", call1(SYS_chdir, "none"));
	show("chdir(file)", call1(SYS_chdir, "a"));
	show("chdir(nowhere)", call1(SYS_chdir, NOWHERE));
	show("chdir(/dev)", call1(SYS_chdir, "/dev"));
	memset(path, 0x7f, sizeof(path));
	show("__getcwd", call2(SYS___getcwd, path, sizeof(path)));
	print_bytes("  bytes", path, 6);
	show("__getcwd, just room", call2(SYS___getcwd, path, 5));
	show("__getcwd, no room", call2(SYS___getcwd, path, 4));
	show("__getcwd, one", call2(SYS___getcwd, NOWHERE, 1));
	show("__getcwd, nowhere", call2(SYS___getcwd, NOWHERE, 16));
	show("fchdir", call1(SYS_fchdir, here));
	show("fchdir(-1)", call1(SYS_fchdir, -1));
	show("fchdir(file)", call1(SYS_fchdir, 3));
	show("fchdir(pipe)", call1(SYS_fchdir, PIPE_IN));
	show("open(a) from there", call3(SYS_open, "a", O_RDONLY, 0));
	close_file(10);
	close_file(here);

	show("chroot(missing)", call1(SYS_chroot, "none"));
	show("chroot(file)", call1(SYS_chroot, "a"));
	show("chroot(nowhere)", call1(SYS_chroot, NOWHERE));
	show("fchroot(-1)", call1(SYS_fchroot, -1));
	show("fchroot(file)", call1(SYS_fchroot, 3));
	show("fchroot(pipe)", call1(SYS_fchroot, PIPE_IN));

	show("revoke(missing)", call1(SYS_revoke, "none"));
	show("revoke(file)", call1(SYS_revoke, "a"));
	show("revoke(nowhere)", call1(SYS_revoke, NOWHERE));
	file = open_file("/dev/null", O_RDWR);
	show("revoke(/dev/null)", call1(SYS_revoke, "/dev/null"));
	close_file(file);
}

void
test_paths(void)
{
	for (int i = 0; i < 260; i++)
		long_name[i] = 'n';
	for (int i = 0; i < 1090; i++)
		long_path[i] = i % 2 == 0 ? '.' : '/';
	page("out.2");
	/* High, out of the way of the descriptors that the tests expect to be free. */
	make_pipe();
	show("to 20", call2(SYS_dup2, PIPE_IN, 20));
	show("to 21", call2(SYS_dup2, PIPE_OUT, 21));
	close_file(PIPE_IN);
	close_file(PIPE_OUT);
	pipe_ends[0] = 20, pipe_ends[1] = 21;
	show("mkdir(t)", call2(SYS_mkdir, "t", 0755));
	show("chdir(t)", call1(SYS_chdir, "t"));
	opening();
	looking();
	names();
	standing();
}
