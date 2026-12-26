/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it runs on stock FreeBSD, for which we have no Swift.
 *
 * `fork` and its sisters, the two waits, groups, sessions, login names, `kill` and the
 * reaper's commands of `procctl`. No process number is written: it differs from run to run.
 */
#include "calls.h"

#define	WNOHANG		1
#define	WNOWAIT		8
#define	WEXITED		16
#define	P_PID		0
#define	P_PGID		2

#define	RFFDG		(1 << 2)
#define	RFPROC		(1 << 4)
#define	RFMEM		(1 << 5)
#define	RFNOWAIT	(1 << 6)
#define	RFCFDG		(1 << 12)
#define	RFSTOPPED	(1 << 17)
#define	RFHIGHPID	(1 << 18)
#define	RFSPAWN		(1u << 31)

static uint64_t
own(void)
{
	return (call0(SYS_getpid).value);
}

static int
forked(void)
{
	return (5);
}

/* The child's and the parent's results of one `fork`. */
static void
both_results(void)
{
	static int status;
	struct result child = call0(SYS_fork);

	if (!child.failed && child.value == 0) {
		show("fork in the child", child);
		(void)call1(SYS_exit, 5);
	}
	(void)call3(SYS_wait4, child.value, &status, 0);
	say("fork in the parent: a second result", child.second);
	say("its status", status);
}

static void
waits(void)
{
	static int status;
	static uint64_t buffer[64], information[12];
	struct result child;

	in_child("a child", forked);
	show("wait4 with no child", call3(SYS_wait4, -1, &status, 0));
	show("wait4 with unknown options", call3(SYS_wait4, -1, &status, 0x100));
	show("wait4 for a process that is no child", call3(SYS_wait4, 1, &status, 0));

	child = call0(SYS_fork);
	if (!child.failed && child.value == 0) {
		hold();
		(void)call1(SYS_exit, 6);
	}
	status = 0x5a5a;
	show("wait4 with WNOHANG, nothing yet", call3(SYS_wait4, child.value, &status, WNOHANG));
	say("the status is left", status);
	release();
	show("wait4, a status nowhere", call3(SYS_wait4, child.value, NOWHERE, 0));
	show("wait4 after that", call3(SYS_wait4, child.value, &status, 0));

	child = call0(SYS_fork);
	if (!child.failed && child.value == 0)
		(void)call1(SYS_exit, 0);
	for (int i = 0; i < 64; i++)
		buffer[i] = 0x1111111111111111ull;
	struct result found = call6(SYS_wait4, child.value, (uint64_t)&status, 0, (uint64_t)buffer, 0, 0);
	say("wait4 with usage found the child", found.value == child.value);
	say("its last word is written", buffer[17] != 0x1111111111111111ull);
	say("the word after it is left", buffer[18] == 0x1111111111111111ull);

	child = call0(SYS_fork);
	if (!child.failed && child.value == 0)
		(void)call1(SYS_exit, 9);
	show("wait6 without what to wait for",
	    call6(SYS_wait6, P_PID, child.value, (uint64_t)&status, 0, 0, 0));
	show("wait6, information nowhere and no such child",
	    call6(SYS_wait6, P_PID, 999999, 0, WEXITED, 0, (uint64_t)NOWHERE));
	found = call6(SYS_wait6, P_PID, child.value, (uint64_t)&status, WEXITED | WNOWAIT, 0,
	    (uint64_t)information);
	say("wait6 that leaves the child", found.value == child.value);
	const uint32_t *words = (const uint32_t *)information;
	say("si_signo", words[0]);
	say("si_errno", words[1]);
	say("si_code", words[2]);
	say("si_pid is the child", words[3] == child.value);
	say("si_uid", words[4]);
	say("si_status", words[5]);
	say("status", status);
	for (int i = 0; i < 64; i++)
		buffer[i] = 0x1111111111111111ull;
	found = call6(SYS_wait6, P_PID, child.value, 0, WEXITED, (uint64_t)buffer, 0);
	say("wait6 again", found.value == child.value);
	say("the children's usage is written", buffer[35] != 0x1111111111111111ull);
	say("the word after it is left", buffer[36] == 0x1111111111111111ull);
	show("wait6 after that", call6(SYS_wait6, P_PID, child.value, 0, WEXITED, 0, 0));

	child = call0(SYS_fork);
	if (!child.failed && child.value == 0) {
		hold();
		(void)call1(SYS_exit, 0);
	}
	for (int i = 0; i < 10; i++)
		information[i] = 0x2222222222222222ull;
	show("wait6 with WNOHANG, nothing yet",
	    call6(SYS_wait6, P_PID, child.value, 0, WEXITED | WNOHANG, 0, (uint64_t)information));
	words = (const uint32_t *)information;
	say("si_signo of a child that goes on", words[0]);
	say("si_code", words[2]);
	say("si_pid is the child", words[3] == child.value);
	say("si_status", words[5]);
	say("the last word", information[9]);
	release();
	(void)call3(SYS_wait4, child.value, &status, 0);
	show("wait6 for a kind that there is not", call6(SYS_wait6, 99, 1, 0, WEXITED, 0, 0));
}

static int
sessions(void)
{
	uint64_t me = own();

	say("getpgrp is not the child", call0(SYS_getpgrp).value != me);
	say("getpgid(0) is getpgrp", call1(SYS_getpgid, 0).value == call0(SYS_getpgrp).value);
	show_success("getsid(0)", call1(SYS_getsid, 0));
	show("getpgid of none", call1(SYS_getpgid, 999999));
	show("getsid of none", call1(SYS_getsid, 999999));
	show("setpgid to a negative group", call2(SYS_setpgid, 0, -1));
	show("setpgid of no child", call2(SYS_setpgid, 999999, 0));
	say("setsid is the child's number", call0(SYS_setsid).value == me);
	say("getsid after it", call1(SYS_getsid, me).value == me);
	say("getpgrp after it", call0(SYS_getpgrp).value == me);
	show("setsid again", call0(SYS_setsid));
	show("setpgid of the leader of a session", call2(SYS_setpgid, 0, 0));

	static char name[64];
	static const char tester[] = "tester", longer[] = "a name that is far too long for any login, really";
	show("setlogin", call1(SYS_setlogin, tester));
	show("getlogin", call2(SYS_getlogin, name, sizeof(name)));
	put("the name is ");
	put(name);
	end_line();
	show("getlogin, too short", call2(SYS_getlogin, name, 6));
	show("getlogin, just long enough", call2(SYS_getlogin, name, 7));
	show("getlogin, nowhere", call2(SYS_getlogin, NOWHERE, 33));
	show("setlogin, too long", call1(SYS_setlogin, longer));
	show("setlogin, nowhere", call1(SYS_setlogin, NOWHERE));
	return (0);
}

static int
groups_of_children(void)
{
	static int status;
	struct result child = call0(SYS_fork);

	if (!child.failed && child.value == 0) {
		hold();
		(void)call1(SYS_exit, 0);
	}
	show("setpgid of a child", call2(SYS_setpgid, child.value, child.value));
	say("its group", call1(SYS_getpgid, child.value).value == child.value);
	show("setpgid to a group that there is not", call2(SYS_setpgid, child.value, 999999));
	show("wait4 for a group", call3(SYS_wait4, -(int64_t)child.value, &status, WNOHANG));
	release();
	struct result found = call6(SYS_wait6, P_PGID, child.value, 0, WEXITED, 0, 0);
	say("wait6 for the group", found.value == child.value);
	return (0);
}

static void
killing(void)
{
	show("kill(self, 0)", call2(SYS_kill, own(), 0));
	show("kill, a signal past the last", call2(SYS_kill, own(), 129));
	show("kill, a negative signal", call2(SYS_kill, own(), -1));
	show("kill of no process", call2(SYS_kill, 999999, 0));
	show("kill of no process, a bad signal", call2(SYS_kill, 999999, 129));
	show("kill of no group", call2(SYS_kill, -999999, 0));
}

static int
closes_ten(void)
{
	(void)call1(SYS_close, 10);
	return (0);
}

static void
rforks(void)
{
	static volatile int flag;
	static int status;
	struct result child;

	show("rfork(0)", call1(SYS_rfork, 0));
	show("rfork, stopped", call1(SYS_rfork, RFPROC | RFSTOPPED));
	show("rfork, a high number", call1(SYS_rfork, RFPROC | RFHIGHPID));
	show("rfork, both tables", call1(SYS_rfork, RFPROC | RFFDG | RFCFDG));
	show("rfork, spawn and more", call1(SYS_rfork, RFSPAWN | RFPROC));
	show("rfork, an unknown bit", call1(SYS_rfork, RFPROC | 1));
	show("rfork, a signal without its flag", call1(SYS_rfork, RFPROC | 1 << 20));

	static const struct {
		const char *what;
		uint64_t flags;
	} tables[] = { { "shared", RFPROC }, { "copied", RFPROC | RFFDG } };
	for (int i = 0; i < 2; i++) {
		(void)call2(SYS_dup2, 3, 10);
		child = call1(SYS_rfork, tables[i].flags);
		if (!child.failed && child.value == 0)
			(void)call1(SYS_exit, closes_ten());
		(void)call3(SYS_wait4, child.value, &status, 0);
		put("the table was ");
		put(tables[i].what);
		end_line();
		show("close of what the child closed", call1(SYS_close, 10));
	}
	child = call1(SYS_rfork, RFPROC | RFCFDG);
	if (!child.failed && child.value == 0) {
		/* An empty table: the transcript is not there. */
		(void)call1(SYS_exit, call1(SYS_close, 1).value);
	}
	(void)call3(SYS_wait4, child.value, &status, 0);
	say("rfork with an empty table", status);

	child = call1(SYS_rfork, RFPROC | RFFDG | RFNOWAIT);
	if (!child.failed && child.value == 0)
		(void)call1(SYS_exit, 0);
	show("wait4 for a child that was given away", call3(SYS_wait4, child.value, &status, 0));

	flag = 0;
	child = share_and_exit(SYS_vfork, 0, &flag);
	say("vfork: the child ran first in this memory", flag);
	(void)call3(SYS_wait4, child.value, &status, 0);
	say("vfork: its status", status);
	flag = 0;
	child = share_and_exit(SYS_rfork, RFSPAWN, &flag);
	say("rfork(RFSPAWN): the child ran first in this memory", flag);
	(void)call3(SYS_wait4, child.value, &status, 0);
	say("rfork(RFSPAWN): its status", status);
	flag = 0;
	child = share_and_exit(SYS_rfork, RFPROC | RFMEM, &flag);
	(void)call3(SYS_wait4, child.value, &status, 0);
	say("rfork(RFMEM): the parent sees the child's write", flag);
}

/* MARK: The reaper */

struct reaper_status {
	uint32_t flags, children, descendants, reaper, first, padding[15];
};
struct reaped {
	uint32_t process, subtree, flags, padding[15];
};
struct reaper_pids {
	uint32_t count, padding[15];
	struct reaped *list;
};
struct reaper_kill {
	int signal;
	uint32_t flags, subtree, killed, first, padding[15];
};

#define	procctl(kind, id, command, data) \
	call6(SYS_procctl, (kind), (id), (command), (uint64_t)(data), 0, 0)

static int
reaper(void)
{
	static struct reaper_status status;
	static struct reaped list[4];
	static int statuses;
	uint64_t me = own();

	show("reap status, of another's child", procctl(P_PID, 0, 4, &status));
	say("its flags", status.flags);
	show("acquire with data", procctl(P_PID, me, 2, &status));
	show("release without having", procctl(P_PID, me, 3, 0));
	show("acquire for another", procctl(P_PID, 1, 2, 0));
	show("acquire for a group", procctl(P_PGID, me, 2, 0));
	show("acquire", procctl(P_PID, me, 2, 0));
	show("acquire again", procctl(P_PID, me, 2, 0));
	show("status", procctl(P_PID, 0, 4, &status));
	say("flags", status.flags);
	say("children", status.children);
	say("descendants", status.descendants);
	say("the first", status.first);
	say("the reaper is itself", status.reaper == me);

	/* A child and a grandchild, which both wait to be killed. */
	struct result child = call0(SYS_fork);
	if (!child.failed && child.value == 0) {
		(void)call0(SYS_fork);
		release();
		for (;;)
			pause_milliseconds(1000);
	}
	hold();
	hold();
	(void)procctl(P_PID, 0, 4, &status);
	say("children", status.children);
	say("descendants", status.descendants);
	struct reaper_pids pids = { 4, { 0 }, list };
	for (int i = 0; i < 4; i++)
		list[i].flags = 0x77;
	show("the list", procctl(P_PID, me, 5, &pids));
	say("the child's subtree", list[0].subtree == child.value && list[1].subtree == child.value);
	say("flags of both", list[0].flags + list[1].flags);
	say("the third is left", list[2].flags);
	struct reaper_pids none = { 4, { 0 }, NOWHERE };
	show("the list, nowhere", procctl(P_PID, me, 5, &none));
	show("the list, nothing said", procctl(P_PID, me, 5, NOWHERE));

	struct reaper_kill killing = { 0, 0, 0, 7, 7, { 0 } };
	show("kill with no signal", procctl(P_PID, me, 6, &killing));
	killing.signal = 15;
	killing.flags = 3;
	show("kill with both flags", procctl(P_PID, me, 6, &killing));
	killing.flags = 4;
	show("kill with an unknown flag", procctl(P_PID, me, 6, &killing));
	killing.flags = 0;
	show("kill them all", procctl(P_PID, me, 6, &killing));
	say("killed", killing.killed);
	say("the first that failed", killing.first);
	show_success("one is waited for", call3(SYS_wait4, -1, &statuses, 0));
	say("its status", statuses);
	show_success("and the other", call3(SYS_wait4, -1, &statuses, 0));
	say("its status", statuses);
	show("kill with nobody there", procctl(P_PID, me, 6, &killing));
	say("killed", killing.killed);
	show("release", procctl(P_PID, me, 3, 0));
	show("release again", procctl(P_PID, me, 3, 0));
	return (0);
}

static void
controls(void)
{
	static struct reaper_status status;

	show("procctl of a process past the last", procctl(P_PID, 100000, 4, &status));
	show("procctl of no process", procctl(P_PID, 99999, 4, &status));
	show("procctl, command 0", procctl(P_PID, 0, 0, 0));
	show("procctl, command 1000", procctl(P_PID, 0, 1000, 0));
	show("reap status, nowhere", procctl(P_PID, 0, 4, NOWHERE));
}

void
test_processes(void)
{
	both_results();
	waits();
	in_child("sessions", sessions);
	in_child("groups of children", groups_of_children);
	killing();
	rforks();
	controls();
	in_child("the reaper", reaper);
}
