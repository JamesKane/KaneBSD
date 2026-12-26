/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it runs on stock FreeBSD, for which we have no Swift.
 *
 * Runs on stock FreeBSD, and records what its line discipline does with random input,
 * output and settings, through a pseudo-terminal. terminal.sh runs it and keeps the
 * transcript, which OracleTests.swift replays against ours.
 */
#include <sys/ioctl.h>
#include <err.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>

static int master, slave;
static uint64_t seed = 0x6b616e65;

static unsigned
pick(unsigned n)
{
	seed ^= seed << 13;
	seed ^= seed >> 7;
	seed ^= seed << 17;
	return (seed % n);
}

static void
hex(char kind, const unsigned char *bytes, size_t n)
{
	printf("%c ", kind);
	for (size_t i = 0; i < n; i++)
		printf("%02x", bytes[i]);
}

/* What has come out at the master. */
static void
drain(void)
{
	unsigned char all[8192], buf[512];
	size_t n = 0;
	ssize_t got;

	while ((got = read(master, buf, sizeof(buf))) > 0 && n + got <= sizeof(all)) {
		memcpy(all + n, buf, got);
		n += got;
	}
	for (size_t at = 0; at < n; at += 64) {
		hex('E', all + at, n - at < 64 ? n - at : 64);
		printf("\n");
	}
}

static const struct { tcflag_t bit; unsigned often; } iflags[] = {
	{ ISTRIP, 8 }, { INLCR, 6 }, { IGNCR, 6 }, { ICRNL, 70 }, { IXON, 50 }, { IXANY, 40 },
	{ IMAXBEL, 50 }, { IUTF8, 50 }, { PARMRK, 8 }, { BRKINT, 50 }, { IXOFF, 8 },
}, oflags[] = {
	{ OPOST, 85 }, { ONLCR, 70 }, { TAB3, 30 }, { ONOEOT, 15 }, { OCRNL, 15 }, { ONOCR, 15 }, { ONLRET, 15 },
}, lflags[] = {
	{ ECHOKE, 60 }, { ECHOE, 75 }, { ECHOK, 30 }, { ECHO, 85 }, { ECHONL, 20 }, { ECHOCTL, 65 },
	{ ISIG, 60 }, { ICANON, 75 }, { ALTWERASE, 25 }, { IEXTEN, 75 }, { NOFLSH, 20 },
};

static void
settings(char kind)
{
	struct termios t;

	if (tcgetattr(slave, &t) != 0)
		err(1, "tcgetattr");
	t.c_iflag = t.c_oflag = t.c_lflag = 0;
	for (unsigned i = 0; i < sizeof(iflags) / sizeof(iflags[0]); i++)
		if (pick(100) < iflags[i].often)
			t.c_iflag |= iflags[i].bit;
	for (unsigned i = 0; i < sizeof(oflags) / sizeof(oflags[0]); i++)
		if (pick(100) < oflags[i].often)
			t.c_oflag |= oflags[i].bit;
	for (unsigned i = 0; i < sizeof(lflags) / sizeof(lflags[0]); i++)
		if (pick(100) < lflags[i].often)
			t.c_lflag |= lflags[i].bit;
	t.c_lflag |= NOKERNINFO;
	t.c_cflag = CS8 | CREAD | HUPCL | CLOCAL;
	t.c_cc[VMIN] = 0;
	t.c_cc[VTIME] = 0;
	t.c_cc[VEOL] = pick(4) == 0 ? ';' : _POSIX_VDISABLE;
	cfsetspeed(&t, B9600);
	if (tcsetattr(slave, TCSANOW, &t) != 0)
		err(1, "tcsetattr");
	printf("%c %x %x %x %x\n", kind, (unsigned)t.c_iflag, (unsigned)t.c_oflag, (unsigned)t.c_lflag, t.c_cc[VEOL]);
	drain();
}

static const char *const typed[] = {
	"a", "b", "c", "d", "e", "f", "g", "X", "1", "_", "-", ".", " ", " ", " ", "\t", "\t", "\r", "\r", "\n",
	"\003", "\004", "\025", "\027", "\022", "\026", "\023", "\021", "\017", "\010", "\177", "\177", "\177",
	"\034", "\032", "\001", "\033", "\000", "\307", "\303\251", "\344\270\255", "\314\201", "\200", "\377", ";",
};

static size_t
some(unsigned char *out, unsigned most)
{
	unsigned count = 1 + pick(most);
	size_t n = 0;

	for (unsigned i = 0; i < count; i++) {
		unsigned which = pick(sizeof(typed) / sizeof(typed[0]));
		size_t length = typed[which][0] == 0 ? 1 : strlen(typed[which]);

		memcpy(out + n, typed[which], length);
		n += length;
	}
	return (n);
}

static void
input(const unsigned char *bytes, size_t n)
{
	ssize_t did = write(master, bytes, n);

	hex('I', bytes, n);
	printf(" %zd\n", did < 0 ? (ssize_t)0 : did);
	drain();
}

static void
reading(size_t most)
{
	unsigned char buf[4096];
	ssize_t got = read(slave, buf, most);

	if (got < 0)
		printf("R %zu ! %d\n", most, errno);
	else {
		printf("R %zu = ", most);
		for (ssize_t i = 0; i < got; i++)
			printf("%02x", buf[i]);
		printf("\n");
	}
	drain();
}

static void
asked(void)
{
	int n = 0;

	if (ioctl(slave, FIONREAD, &n) != 0)
		err(1, "FIONREAD");
	printf("F %d\n", n);
}

static void
open_pair(void)
{
	master = posix_openpt(O_RDWR | O_NOCTTY);
	if (master < 0 || grantpt(master) != 0 || unlockpt(master) != 0)
		err(1, "posix_openpt");
	slave = open(ptsname(master), O_RDWR | O_NOCTTY | O_NONBLOCK);
	if (slave < 0)
		err(1, "the slave");
	if (fcntl(master, F_SETFL, O_NONBLOCK) != 0)
		err(1, "fcntl");
}

static void
random_case(void)
{
	unsigned char bytes[128];
	unsigned steps = 4 + pick(30);

	open_pair();
	settings('C');
	for (unsigned step = 0; step < steps; step++) {
		unsigned what = pick(100);

		if (what < 55) {
			size_t n = some(bytes, 6);

			input(bytes, n);
		} else if (what < 70) {
			size_t n = some(bytes, 8);
			ssize_t did = write(slave, bytes, n);

			hex('W', bytes, n);
			printf(" %zd\n", did < 0 ? (ssize_t)0 : did);
			drain();
		} else if (what < 84) {
			reading(1 + pick(pick(2) ? 4 : 40));
		} else if (what < 90) {
			asked();
		} else if (what < 97) {
			settings('S');
		} else {
			int which = 1 + pick(3);

			if (ioctl(slave, TIOCFLUSH, &which) != 0)
				err(1, "TIOCFLUSH");
			printf("X %d\n", which);
			drain();
		}
	}
	for (unsigned i = 0; i < 4; i++)
		reading(64);
	printf("Z\n");
	close(slave);
	close(master);
}

/* Fills the queues, and goes on. */
static void
full_case(int canonical, int with_bell, int line_first)
{
	struct termios t;
	unsigned char bytes[128];

	open_pair();
	tcgetattr(slave, &t);
	t.c_iflag = ICRNL | (with_bell ? IMAXBEL : 0) | IXON;
	t.c_oflag = OPOST | ONLCR;
	t.c_lflag = NOKERNINFO | ECHO | ECHOE | (canonical ? ICANON : 0);
	t.c_cflag = CS8 | CREAD | HUPCL | CLOCAL;
	t.c_cc[VMIN] = 0;
	t.c_cc[VTIME] = 0;
	t.c_cc[VEOL] = _POSIX_VDISABLE;
	cfsetspeed(&t, B9600);
	tcsetattr(slave, TCSANOW, &t);
	printf("C %x %x %x %x\n", (unsigned)t.c_iflag, (unsigned)t.c_oflag, (unsigned)t.c_lflag, t.c_cc[VEOL]);
	if (line_first)
		input((const unsigned char *)"first\r", 6);
	for (unsigned i = 0; i < 26; i++) {
		memset(bytes, 'a' + i, 100);
		input(bytes, 100);
		asked();
	}
	input((const unsigned char *)"\177\177\r", 3);
	for (unsigned i = 0; i < 30; i++)
		reading(100);
	input((const unsigned char *)"after\r", 6);
	for (unsigned i = 0; i < 30; i++)
		reading(100);
	/* The output queue, with nobody taking from it. */
	memset(bytes, 'o', 127);
	for (unsigned i = 0; i < 20; i++) {
		ssize_t did = write(slave, bytes, 127);

		/* A small letter: nothing is taken from the master yet. */
		hex('w', bytes, 127);
		printf(" %zd\n", did < 0 ? (ssize_t)0 : did);
	}
	drain();
	printf("Z\n");
	close(slave);
	close(master);
}

int
main(void)
{
	setvbuf(stdout, NULL, _IOFBF, 1 << 16);
	for (unsigned i = 0; i < 700; i++)
		random_case();
	for (int i = 0; i < 4; i++)
		full_case(i & 1, i >> 1, 0);
	full_case(1, 1, 1);
	printf("T\n");
	return (0);
}
