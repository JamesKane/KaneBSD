/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it runs on stock FreeBSD, for which we have no Swift.
 *
 * Who a process is, its limits, its priority and its usage. Each change is made in a child:
 * the program is root, and must stay so.
 */
#include "calls.h"

#define	RLIMIT_FSIZE	1
#define	RLIMIT_CORE	4
#define	RLIMIT_MEMLOCK	6
#define	RLIMIT_NPROC	7
#define	RLIMIT_NOFILE	8

static uint32_t ids[3], list[64];

static void
users(const char *what)
{
	ids[0] = ids[1] = ids[2] = 99;
	(void)call3(SYS_getresuid, &ids[0], &ids[1], &ids[2]);
	put(what);
	put(" leaves users ");
	put_number(ids[0]);
	put(" ");
	put_number(ids[1]);
	put(" ");
	put_number(ids[2]);
	end_line();
}

static void
groups(const char *what)
{
	ids[0] = ids[1] = ids[2] = 99;
	(void)call3(SYS_getresgid, &ids[0], &ids[1], &ids[2]);
	put(what);
	put(" leaves groups ");
	put_number(ids[0]);
	put(" ");
	put_number(ids[1]);
	put(" ");
	put_number(ids[2]);
	end_line();
}

static void
supplementary(void)
{
	struct result count = call2(SYS_getgroups, 64, list);

	put("supplementary groups");
	for (uint64_t i = 0; i < count.value && i < 64; i++) {
		put(" ");
		put_number(list[i]);
	}
	end_line();
}

static int
real_user(void)
{
	say("issetugid before", call0(SYS_issetugid).value);
	show("setuid(1001)", call1(SYS_setuid, 1001));
	users("setuid");
	say("issetugid after", call0(SYS_issetugid).value);
	show("setuid(0) after", call1(SYS_setuid, 0));
	show("seteuid(0) after", call1(SYS_seteuid, 0));
	show("seteuid(1001)", call1(SYS_seteuid, 1001));
	show("setreuid(-1, -1)", call2(SYS_setreuid, -1, -1));
	show("setreuid(0, -1)", call2(SYS_setreuid, 0, -1));
	show("setresuid(-1, 0, -1)", call3(SYS_setresuid, -1, 0, -1));
	show("setgroups as a user", call2(SYS_setgroups, 0, 0));
	users("all of that");
	return (0);
}

static int
effective_user(void)
{
	show("seteuid(5)", call1(SYS_seteuid, 5));
	users("seteuid");
	show("seteuid(0)", call1(SYS_seteuid, 0));
	show("setreuid(7, 8)", call2(SYS_setreuid, 7, 8));
	users("setreuid");
	return (0);
}

static int
three_users(void)
{
	static uint32_t one, two;

	show("setresuid(1, 2, 3)", call3(SYS_setresuid, 1, 2, 3));
	users("setresuid");
	one = two = 99;
	show("getresuid, one place nowhere", call3(SYS_getresuid, &one, NOWHERE, &two));
	say("the first", one);
	say("the third", two);
	show("getresuid, no places", call3(SYS_getresuid, 0, 0, 0));
	return (0);
}

static int
group_changes(void)
{
	show("setgid(20)", call1(SYS_setgid, 20));
	groups("setgid");
	show("setegid(21)", call1(SYS_setegid, 21));
	groups("setegid");
	show("setregid(22, -1)", call2(SYS_setregid, 22, -1));
	groups("setregid");
	show("setresgid(23, 24, 25)", call3(SYS_setresgid, 23, 24, 25));
	groups("setresgid");

	static const uint32_t given[] = { 9, 3, 9, 5 };
	show("setgroups of four", call2(SYS_setgroups, 4, given));
	supplementary();
	show("getgroups, how many", call2(SYS_getgroups, 0, 0));
	show("getgroups, too few", call2(SYS_getgroups, 1, list));
	show("getgroups, a negative size", call2(SYS_getgroups, -1, list));
	show("getgroups, nowhere", call2(SYS_getgroups, 64, NOWHERE));
	show("setgroups, too many", call2(SYS_setgroups, 1024, given));
	show("setgroups, a negative count", call2(SYS_setgroups, -1, given));
	show("setgroups, nowhere", call2(SYS_setgroups, 1, NOWHERE));
	show("getgroups of 14", call2(SYS_freebsd14_getgroups, 64, list));
	say("the first is the effective", list[0]);
	say("the second", list[1]);
	show("setgroups of 14", call2(SYS_freebsd14_setgroups, 3, given));
	supplementary();
	groups("it");
	show("setgroups of none", call2(SYS_setgroups, 0, 0));
	show("getgroups, how many", call2(SYS_getgroups, 0, 0));
	return (0);
}

struct setcred {
	uint32_t user, real_user, saved_user, group, real_group, saved_group, padding, count;
	const uint32_t *groups;
	void *label;
};

#define	setcred(flags, credential, size) call3(SYS_setcred, (flags), (credential), (size))

static int
all_at_once(void)
{
	static const uint32_t given[] = { 12, 11 };
	static struct setcred wanted = { 7, 8, 9, 10, 13, 14, 0, 2, given, 0 };

	show("setcred, a wrong size", setcred(1, &wanted, 40));
	show("setcred, a wrong size and nowhere", setcred(1, NOWHERE, 40));
	show("setcred, nowhere", setcred(1, NOWHERE, sizeof(wanted)));
	show("setcred, an unknown flag", setcred(0x100, &wanted, sizeof(wanted)));
	show("setcred of everything", setcred(0x7f, &wanted, sizeof(wanted)));
	users("setcred");
	groups("setcred");
	supplementary();
	show("setcred as a user", setcred(1, &wanted, sizeof(wanted)));
	return (0);
}

static void
limits(uint32_t which, const char *what)
{
	static uint64_t limit[3];

	limit[0] = limit[1] = limit[2] = 77;
	show(what, call2(SYS_getrlimit, which, limit));
	say("current", limit[0]);
	say("maximum", limit[1]);
	say("the word after", limit[2]);
}

static int
own_limits(void)
{
	static uint64_t limit[2] = { 100, 200 };
	static uint64_t used;

	show("setrlimit", call2(SYS_setrlimit, RLIMIT_CORE, limit));
	limits(RLIMIT_CORE, "getrlimit");
	limit[0] = 300;
	show("setrlimit, more now than at most", call2(SYS_setrlimit, RLIMIT_CORE, limit));
	limits(RLIMIT_CORE, "getrlimit");
	show("getrlimit of none", call2(SYS_getrlimit, 17, limit));
	show("getrlimit, nowhere", call2(SYS_getrlimit, RLIMIT_CORE, NOWHERE));
	show("setrlimit of none", call2(SYS_setrlimit, 17, limit));
	show("setrlimit of none, nowhere", call2(SYS_setrlimit, 17, NOWHERE));

	show("getrlimitusage, unknown flags", call3(SYS_getrlimitusage, RLIMIT_NOFILE, 2, &used));
	show("getrlimitusage of none", call3(SYS_getrlimitusage, 17, 0, &used));
	show("getrlimitusage of a file's size", call3(SYS_getrlimitusage, RLIMIT_FSIZE, 0, &used));
	show_success("getrlimitusage of descriptors", call3(SYS_getrlimitusage, RLIMIT_NOFILE, 0, &used));
	show("getrlimitusage, nowhere", call3(SYS_getrlimitusage, RLIMIT_NOFILE, 0, NOWHERE));

	limit[0] = limit[1] = 20;
	show("setrlimit of descriptors", call2(SYS_setrlimit, RLIMIT_NOFILE, limit));
	show("dup2 past the limit", call2(SYS_dup2, 3, 25));

	show("setuid(1002)", call1(SYS_setuid, 1002));
	limit[0] = limit[1] = 1000;
	show("raising a hard limit as a user", call2(SYS_setrlimit, RLIMIT_CORE, limit));
	used = 0;
	show("processes of the new user", call3(SYS_getrlimitusage, RLIMIT_NPROC, 0, &used));
	say("they are", used);
	return (0);
}

/* The process's place goes to the new user's count, and counts against the new limit. */
static int
moved_place(void)
{
	static uint64_t limit[2] = { 1, 1 };
	static int status;

	(void)call2(SYS_setrlimit, RLIMIT_NPROC, limit);
	show("setuid(1003), with a limit of one process", call1(SYS_setuid, 1003));
	struct result child = call0(SYS_fork);
	if (!child.failed && child.value == 0)
		(void)call1(SYS_exit, 0);
	show_success("fork", child);
	if (!child.failed)
		(void)call3(SYS_wait4, child.value, &status, 0);
	return (0);
}

static int
priorities(void)
{
	show("getpriority of itself", call2(SYS_getpriority, 0, 0));
	show("setpriority 5", call3(SYS_setpriority, 0, 0, 5));
	show("getpriority", call2(SYS_getpriority, 0, 0));
	show("setpriority 100", call3(SYS_setpriority, 0, 0, 100));
	show("getpriority", call2(SYS_getpriority, 0, 0));
	show("setpriority -100", call3(SYS_setpriority, 0, 0, -100));
	show("getpriority", call2(SYS_getpriority, 0, 0));
	show("getpriority of no kind", call2(SYS_getpriority, 3, 0));
	show("setpriority of no kind", call3(SYS_setpriority, 3, 0, 0));
	show("getpriority of nobody", call2(SYS_getpriority, 0, 999999));
	show("setpriority of nobody", call3(SYS_setpriority, 0, 999999, 0));
	show("getpriority of a user with no process", call2(SYS_getpriority, 2, 4242));
	(void)call3(SYS_setpriority, 0, 0, 0);
	show("setuid(1004)", call1(SYS_setuid, 1004));
	show("lowering as a user", call3(SYS_setpriority, 0, 0, -1));
	show("raising as a user", call3(SYS_setpriority, 0, 0, 3));
	show("another user's process", call3(SYS_setpriority, 0, 1, 3));
	show("getpriority of itself", call2(SYS_getpriority, 0, 0));
	return (0);
}

static void
usage(void)
{
	static uint64_t buffer[24];

	show("getrusage of nothing known", call2(SYS_getrusage, 2, buffer));
	show("getrusage of nothing known, nowhere", call2(SYS_getrusage, 2, NOWHERE));
	show("getrusage, nowhere", call2(SYS_getrusage, 0, NOWHERE));
	static const uint64_t kinds[] = { 0, (uint64_t)-1, 1 };
	for (int kind = 0; kind < 3; kind++) {
		for (int i = 0; i < 24; i++)
			buffer[i] = 0x1111111111111111ull;
		show("getrusage", call2(SYS_getrusage, kinds[kind], buffer));
		say("its last word is written", buffer[17] != 0x1111111111111111ull);
		say("the word after it is left", buffer[18] == 0x1111111111111111ull);
	}
}

static int
in_capability_mode(void)
{
	static struct setcred none;
	static uint64_t status[10];

	show("cap_enter", call0(SYS_cap_enter));
	show("kill of another", call2(SYS_kill, 1, 0));
	show("kill of itself", call2(SYS_kill, call0(SYS_getpid).value, 0));
	show("getpgid of another", call1(SYS_getpgid, 1));
	show_success("getpgid of itself", call1(SYS_getpgid, call0(SYS_getpid).value));
	show("getsid of another", call1(SYS_getsid, 1));
	show("getpriority of itself", call2(SYS_getpriority, 0, 0));
	show("getpriority of a group", call2(SYS_getpriority, 1, 0));
	show("setpriority of another", call3(SYS_setpriority, 0, 1, 0));
	show("setpriority of itself", call3(SYS_setpriority, 0, 0, 1));
	show("procctl of itself, the reaper's", call6(SYS_procctl, 0, 0, 4, (uint64_t)status, 0, 0));
	show("procctl of another", call6(SYS_procctl, 0, 1, 1000, 0, 0, 0));
	show("procctl of a group", call6(SYS_procctl, 2, 0, 0, 0, 0, 0));
	show("procctl of a process past the last", call6(SYS_procctl, 0, 100000, 4, 0, 0, 0));
	show("wait4 with no child", call3(SYS_wait4, -1, 0, 0));
	show("setcred", setcred(1, &none, sizeof(none)));
	show("setlogin", call1(SYS_setlogin, "x"));
	show("thr_kill2 of another", call3(SYS_thr_kill2, 1, 1, 0));
	show("sigqueue to another", call3(SYS_sigqueue, 1, 0, 0));
	show("thr_new, nowhere", call2(SYS_thr_new, NOWHERE, 8));
	show("setuid(1005)", call1(SYS_setuid, 1005));
	return (0);
}

void
test_credentials(void)
{
	in_child("the real user", real_user);
	in_child("the effective user", effective_user);
	in_child("three users", three_users);
	in_child("groups", group_changes);
	in_child("setcred", all_at_once);
	in_child("limits", own_limits);
	in_child("a moved place", moved_place);
	in_child("priorities", priorities);
	usage();
	in_child("capability mode", in_capability_mode);
	users("after all of them, the program");
}
