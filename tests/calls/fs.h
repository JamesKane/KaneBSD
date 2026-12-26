/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it runs on stock FreeBSD, for which we have no Swift.
 *
 * What the tests of the file system's calls share. They work in the directory "t", which
 * the first of them makes and the last removes.
 */
#pragma once
#include "calls.h"

#include <sys/types.h>
#include <sys/capsicum.h>
#include <sys/dirent.h>
#include <sys/fcntl.h>
#include <sys/filio.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/_termios.h>
#include <sys/ttycom.h>
#include <sys/unistd.h>

/* calls.c has them. */
void *memset(void *to, int byte, size_t length);
void *memcpy(void *to, const void *from, size_t length);

#define	call4(n, a, b, c, d)	call6(n, (uint64_t)(a), (uint64_t)(b), (uint64_t)(c), (uint64_t)(d), 0, 0)
#define	call5(n, a, b, c, d, e)	\
	call6(n, (uint64_t)(a), (uint64_t)(b), (uint64_t)(c), (uint64_t)(d), (uint64_t)(e), 0)

/* `show` of a call whose second result is not its own, so the third argument is `KEPT`. */
#define	CHECK(what, truth)	say(what, (truth) ? 1 : 0)

/*
 * The transcript goes on in a new file: one may not grow past `RLIMIT_FSIZE`. record.sh and
 * image/CallTest.swift put them together again.
 */
void page(const char *path);
/*
 * A pipe of `pipe2`: stock's descriptors 7 to 9 are fifos of its script, which ours are not.
 */
void make_pipe(void);
extern int pipe_ends[2];
#define	PIPE_IN		((uint64_t)pipe_ends[0])
#define	PIPE_OUT	((uint64_t)pipe_ends[1])
void print_bytes(const char *what, const void *at, uint64_t length);
/* Opens, and says only when it fails. */
uint64_t open_file(const char *path, int flags);
void close_file(uint64_t file);
/* Kind, permissions, links, owner, size and flags: what `fstatat` says that is fixed. */
void show_status(const char *what, const char *path, int flags);
void print_status(const struct stat *status);
