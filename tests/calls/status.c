/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it runs on stock FreeBSD, for which we have no Swift.
 *
 * What is said of a file and of its filesystem, and how it is changed.
 */
#include "fs.h"

static struct stat status;

static void
mode_of(const char *path)
{
	if (!call4(SYS_fstatat, AT_FDCWD, path, &status, AT_SYMLINK_NOFOLLOW).failed) {
		say("  mode", status.st_mode);
		say("  owner", status.st_uid);
		say("  group", status.st_gid);
		say("  flags", status.st_flags);
	}
}

/* The access and modification times, which the test has set. */
static void
times_of(const char *path)
{
	if (!call4(SYS_fstatat, AT_FDCWD, path, &status, AT_SYMLINK_NOFOLLOW).failed) {
		say("  atime", status.st_atim.tv_sec);
		say("  atime nanoseconds", status.st_atim.tv_nsec);
		say("  mtime", status.st_mtim.tv_sec);
		say("  mtime nanoseconds", status.st_mtim.tv_nsec);
	}
}

static void
modes(void)
{
	uint64_t file;

	close_file(open_file("m", O_RDONLY));
	show("open(m)", call3(SYS_open, "m", O_CREAT | O_RDWR, 0644));
	close_file(6);
	show("symlink", call2(SYS_symlink, "m", "ml"));
	show("chmod", call2(SYS_chmod, "ml", 0177777));
	mode_of("m");
	show("lchmod", call2(SYS_lchmod, "ml", 0700));
	mode_of("ml");
	mode_of("m");
	show("chmod(missing)", call2(SYS_chmod, "none", 0));
	show("chmod(nowhere)", call2(SYS_chmod, NOWHERE, 0));
	file = open_file("m", O_RDONLY);
	show("fchmod", call2(SYS_fchmod, file, 0640));
	mode_of("m");
	show("fchmod(-1)", call2(SYS_fchmod, -1, 0));
	show("fchmod(pipe)", call2(SYS_fchmod, PIPE_IN, 0600));
	show("fchmodat", call4(SYS_fchmodat, AT_FDCWD, "m", 0604, 0));
	mode_of("m");
	show("fchmodat, unknown flag", call4(SYS_fchmodat, -1, NOWHERE, 0, 1));
	show("fchmodat(EMPTY)", call4(SYS_fchmodat, file, "", 0600, AT_EMPTY_PATH));
	mode_of("m");

	show("chown", call3(SYS_chown, "m", 5, 7));
	mode_of("m");
	show("chown, keep both", call3(SYS_chown, "m", -1, -1));
	show("chown, keep the owner", call3(SYS_chown, "m", -1, 9));
	mode_of("m");
	show("lchown", call3(SYS_lchown, "ml", 11, 12));
	mode_of("ml");
	mode_of("m");
	show("fchown", call3(SYS_fchown, file, 0, 0));
	mode_of("m");
	show("fchown(-1)", call3(SYS_fchown, -1, 0, 0));
	show("fchown(pipe)", call3(SYS_fchown, PIPE_IN, 0, 0));
	show("fchownat", call5(SYS_fchownat, AT_FDCWD, "ml", 13, 14, AT_SYMLINK_NOFOLLOW));
	mode_of("ml");
	show("fchownat, unknown flag", call5(SYS_fchownat, -1, NOWHERE, 0, 0, 1));
	show("chown(nowhere)", call3(SYS_chown, NOWHERE, 0, 0));
	/* A change of the owner takes the set-id bits. */
	call2(SYS_chmod, "m", 06755);
	show("chown of a set-id file", call3(SYS_chown, "m", 1, 1));
	mode_of("m");

	show("chflags", call2(SYS_chflags, "m", UF_NODUMP));
	mode_of("m");
	show("lchflags", call2(SYS_lchflags, "ml", UF_HIDDEN));
	mode_of("ml");
	show("fchflags", call2(SYS_fchflags, file, UF_IMMUTABLE));
	show("chmod of an immutable file", call2(SYS_chmod, "m", 0600));
	show("unlink of one", call1(SYS_unlink, "m"));
	show("open of one for writing", call3(SYS_open, "m", O_WRONLY, 0));
	show("chflagsat", call4(SYS_chflagsat, AT_FDCWD, "m", 0, 0));
	mode_of("m");
	show("chflags(all ones)", call2(SYS_chflags, "m", -1));
	show("fchflags(pipe)", call2(SYS_fchflags, PIPE_IN, 0));
	show("chflagsat, unknown flag", call4(SYS_chflagsat, -1, NOWHERE, 0, 1));
	close_file(file);
}

static void
times(void)
{
	static int64_t values[4];
	static const int64_t set[4] = { 1000, 2000, 3000, 4000 };
	uint64_t file = open_file("m", O_RDONLY);

	memcpy(values, set, sizeof(values));
	show("utimes", call2(SYS_utimes, "m", values));
	times_of("m");
	values[1] = 1000000;
	show("utimes, too many microseconds", call2(SYS_utimes, "none", values));
	values[1] = 0;
	values[3] = -1;
	show("utimes, fewer than none", call2(SYS_utimes, "m", values));
	show("utimes, nowhere", call2(SYS_utimes, "none", NOWHERE));
	show("utimes, now", call2(SYS_utimes, "m", 0));
	memcpy(values, set, sizeof(values));
	values[0] = 5;
	show("lutimes", call2(SYS_lutimes, "ml", values));
	times_of("ml");
	show("futimes", call2(SYS_futimes, file, values));
	times_of("m");
	values[0] = 6;
	show("futimesat", call3(SYS_futimesat, AT_FDCWD, "m", values));
	times_of("m");
	show("futimes(-1, nowhere)", call2(SYS_futimes, -1, NOWHERE));

	values[0] = 100, values[1] = 999999999, values[2] = 200, values[3] = 5;
	show("utimensat", call4(SYS_utimensat, AT_FDCWD, "m", values, 0));
	times_of("m");
	values[1] = 1000000000;
	show("utimensat, too many nanoseconds", call4(SYS_utimensat, AT_FDCWD, "none", values, 0));
	values[1] = UTIME_OMIT, values[3] = 7;
	show("utimensat, one omitted", call4(SYS_utimensat, AT_FDCWD, "m", values, 0));
	times_of("m");
	values[3] = UTIME_OMIT;
	show("utimensat, both omitted", call4(SYS_utimensat, AT_FDCWD, "m", values, 0));
	show("  of a missing file", call4(SYS_utimensat, AT_FDCWD, "none", values, 0));
	show("futimens, both omitted, no file", call2(SYS_futimens, -1, values));
	values[1] = UTIME_NOW, values[3] = UTIME_NOW;
	show("utimensat, now", call4(SYS_utimensat, AT_FDCWD, "m", values, 0));
	show("utimensat, unknown flag", call4(SYS_utimensat, -1, NOWHERE, NOWHERE, 1));
	show("utimensat, nowhere", call4(SYS_utimensat, AT_FDCWD, "none", NOWHERE, 0));
	values[0] = 300, values[1] = 0, values[2] = 400, values[3] = 0;
	show("futimens", call2(SYS_futimens, file, values));
	times_of("m");
	show("futimens(pipe)", call2(SYS_futimens, PIPE_IN, values));
	close_file(file);
}

static void
lengths(void)
{
	uint64_t file = open_file("m", O_RDWR);

	show("truncate", call2(SYS_truncate, "m", 100));
	call4(SYS_fstatat, AT_FDCWD, "m", &status, 0);
	say("  size", status.st_size);
	show("truncate, less than nothing", call2(SYS_truncate, "none", -1));
	show("truncate, past the limit", call2(SYS_truncate, "m", 65536));
	show("truncate(dir)", call2(SYS_truncate, ".", 0));
	show("truncate(missing)", call2(SYS_truncate, "none", 0));
	show("truncate(nowhere)", call2(SYS_truncate, NOWHERE, 0));
	show("truncate(device)", call2(SYS_truncate, "/dev/null", 0));
	show("ftruncate", call2(SYS_ftruncate, file, 3));
	call2(SYS_fstat, file, &status);
	say("  size", status.st_size);
	show("ftruncate, less than nothing", call2(SYS_ftruncate, -1, -1));
	show("ftruncate(-1)", call2(SYS_ftruncate, -1, 0));
	show("ftruncate(read only)", call2(SYS_ftruncate, 3, 0));
	show("ftruncate(pipe)", call2(SYS_ftruncate, PIPE_OUT, 0));
	show("ftruncate, past the limit", call2(SYS_ftruncate, file, 65536));
	show("fsync", call1(SYS_fsync, file));
	show("fdatasync", call1(SYS_fdatasync, file));
	show("fsync(-1)", call1(SYS_fsync, -1));
	show("fsync(pipe)", call1(SYS_fsync, PIPE_OUT));
	show("fdatasync(pipe)", call1(SYS_fdatasync, PIPE_IN));
	show("sync", call0(SYS_sync));
	close_file(file);
}

static void
limits(void)
{
	/* Every `_PC_` number there is, and some there are not, of each kind of file. */
	static const char *paths[] = { "m", ".", "/dev/null" };
	uint64_t pipe_end = PIPE_IN;

	for (unsigned p = 0; p < 3; p++) {
		put("pathconf of ");
		put(paths[p]);
		end_line();
		for (int name = 0; name <= 72; name++) {
			struct result result;

			if (name > 23 && name < 49)
				continue;
			result = call2(SYS_pathconf, paths[p], name);
			put("  ");
			put_number(name);
			show("", result);
		}
	}
	for (int name = 1; name <= 9; name++) {
		put("fpathconf of a pipe, ");
		put_number(name);
		show("", call2(SYS_fpathconf, pipe_end, name));
	}
	show("fpathconf of a pipe, 53", call2(SYS_fpathconf, pipe_end, 53));
	show("fpathconf(3, NAME_MAX)", call2(SYS_fpathconf, 3, _PC_NAME_MAX));
	show("fpathconf(-1)", call2(SYS_fpathconf, -1, 53));
	show("lpathconf of a link", call2(SYS_lpathconf, "ml", _PC_NAME_MAX));
	show("pathconf(missing)", call2(SYS_pathconf, "none", 1));
	show("pathconf(nowhere)", call2(SYS_pathconf, NOWHERE, 1));
}

/* The fields of `struct statfs` that are not the machine's to choose. */
static void
print_statfs(const struct statfs *fs, int with_mount)
{
	say("  version", fs->f_version);
	say("  name max", fs->f_namemax);
	say("  owner", fs->f_owner);
	print_bytes("  type", fs->f_fstypename, MFSNAMELEN);
	if (with_mount) {
		print_bytes("  from", fs->f_mntfromname, 16);
		print_bytes("  on", fs->f_mntonname, 16);
		say("  block size", fs->f_bsize);
		say("  flags", fs->f_flags);
		uint64_t rest = 0;
		for (unsigned i = 4; i < sizeof(fs->f_mntonname); i++)
			rest |= fs->f_mntonname[i] | fs->f_mntfromname[i];
		say("  the rest of the names", rest);
		for (unsigned i = 0; i < sizeof(fs->f_charspare); i++)
			rest |= fs->f_charspare[i];
		for (unsigned i = 0; i < sizeof(fs->f_spare) / sizeof(fs->f_spare[0]); i++)
			rest |= fs->f_spare[i];
		say("  the spares", rest);
	}
}

static void
filesystems(void)
{
	static struct statfs fs, other;
	static struct statfs all[16];
	struct result result;
	uint64_t file = open_file("/dev/null", O_RDONLY);

	memset(&fs, 0xa5, sizeof(fs));
	show("statfs(/dev/null)", call2(SYS_statfs, "/dev/null", &fs));
	print_statfs(&fs, 1);
	memset(&other, 0xa5, sizeof(other));
	show("fstatfs of it", call2(SYS_fstatfs, file, &other));
	print_statfs(&other, 1);
	CHECK("  the same id", fs.f_fsid.val[0] == other.f_fsid.val[0] && fs.f_fsid.val[1] == other.f_fsid.val[1]);
	memset(&fs, 0xa5, sizeof(fs));
	show("statfs(.)", call2(SYS_statfs, ".", &fs));
	print_statfs(&fs, 0);
	say("  local", (fs.f_flags & MNT_LOCAL) != 0);
	show("statfs(missing)", call2(SYS_statfs, "none", &fs));
	show("statfs(., nowhere)", call2(SYS_statfs, ".", NOWHERE));
	show("statfs(nowhere)", call2(SYS_statfs, NOWHERE, &fs));
	show("fstatfs(-1)", call2(SYS_fstatfs, -1, &fs));
	show("fstatfs(pipe)", call2(SYS_fstatfs, PIPE_IN, &fs));
	show("fstatfs(., nowhere)", call2(SYS_fstatfs, 3, NOWHERE));

	result = call3(SYS_getfsstat, 0, 0, MNT_WAIT);
	CHECK("getfsstat counts two or more", !result.failed && result.value >= 2);
	result = call3(SYS_getfsstat, all, sizeof(all), MNT_NOWAIT);
	CHECK("getfsstat fills as many", !result.failed && result.value >= 2);
	CHECK("  the first is the root", (all[0].f_flags & MNT_ROOTFS) != 0 && all[0].f_mntonname[0] == '/' && all[0].f_mntonname[1] == 0);
	show("getfsstat, room for one", call3(SYS_getfsstat, all, sizeof(all[0]), MNT_WAIT));
	show("getfsstat, room for none", call3(SYS_getfsstat, all, sizeof(all[0]) - 1, MNT_WAIT));
	show("getfsstat, no mode", call3(SYS_getfsstat, all, sizeof(all), 0));
	show("getfsstat, another mode", call3(SYS_getfsstat, all, sizeof(all), 3));
	show("getfsstat, less than no room", call3(SYS_getfsstat, all, -1, MNT_WAIT));
	show("getfsstat, nowhere", call3(SYS_getfsstat, NOWHERE, sizeof(all), MNT_WAIT));
	close_file(file);
}

void
test_status(void)
{
	page("../out.3");
	modes();
	times();
	lengths();
	limits();
	filesystems();
	call2(SYS_chflags, "m", 0);
	call1(SYS_unlink, "m");
	call1(SYS_unlink, "ml");
}
