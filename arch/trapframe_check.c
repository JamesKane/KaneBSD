/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because it compares two C structures, and holds nothing else.
 */
#include <sys/types.h>
#include <machine/frame.h>
#include "trapframe.h"

#define	SAME(member) \
	static_assert(offsetof(struct trap_frame, member) == offsetof(struct trapframe, tf_##member))
#if defined(__x86_64__)
SAME(rdi);
SAME(rsi);
SAME(rdx);
SAME(rcx);
SAME(r8);
SAME(r9);
SAME(rax);
SAME(rbx);
SAME(rbp);
SAME(r10);
SAME(r11);
SAME(r12);
SAME(r13);
SAME(r14);
SAME(r15);
SAME(trapno);
SAME(fs);
SAME(gs);
SAME(addr);
SAME(flags);
SAME(es);
SAME(ds);
SAME(err);
SAME(rip);
SAME(cs);
SAME(rflags);
SAME(rsp);
SAME(ss);
#elif defined(__aarch64__)
SAME(sp);
SAME(lr);
SAME(elr);
SAME(spsr);
SAME(esr);
SAME(far);
SAME(x);
#elif defined(__riscv)
SAME(ra);
SAME(sp);
SAME(gp);
SAME(tp);
SAME(t);
SAME(s);
SAME(a);
SAME(sepc);
SAME(sstatus);
SAME(stval);
SAME(scause);
#endif
static_assert(sizeof(struct trap_frame) == sizeof(struct trapframe));
