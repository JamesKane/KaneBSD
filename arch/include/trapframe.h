/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because assembly fills the frame by offset.
 *
 * The registers of the code that a trap interrupted, in the order of FreeBSD's struct
 * trapframe (machine/frame.h), so that what is written about its entry code holds here.
 * arch/trapframe_check.c compares the two.
 */
#pragma once

#if defined(__x86_64__)
#define	FRAME_RDI	0
#define	FRAME_RSI	8
#define	FRAME_RDX	16
#define	FRAME_RCX	24
#define	FRAME_R8	32
#define	FRAME_R9	40
#define	FRAME_RAX	48
#define	FRAME_RBX	56
#define	FRAME_RBP	64
#define	FRAME_R10	72
#define	FRAME_R11	80
#define	FRAME_R12	88
#define	FRAME_R13	96
#define	FRAME_R14	104
#define	FRAME_R15	112
#define	FRAME_TRAPNO	120
#define	FRAME_FS	124
#define	FRAME_GS	126
#define	FRAME_ADDR	128
#define	FRAME_FLAGS	136
#define	FRAME_ES	140
#define	FRAME_DS	142
#define	FRAME_ERR	144
#define	FRAME_RIP	152
#define	FRAME_CS	160
#define	FRAME_RFLAGS	168
#define	FRAME_RSP	176
#define	FRAME_SS	184
#define	FRAME_SIZE	192	/* the stack stays aligned to 16 */
#ifndef __ASSEMBLER__
#include <stddef.h>
#include <stdint.h>
struct trap_frame {
	uint64_t	 rdi;
	uint64_t	 rsi;
	uint64_t	 rdx;
	uint64_t	 rcx;
	uint64_t	 r8;
	uint64_t	 r9;
	uint64_t	 rax;
	uint64_t	 rbx;
	uint64_t	 rbp;
	uint64_t	 r10;
	uint64_t	 r11;
	uint64_t	 r12;
	uint64_t	 r13;
	uint64_t	 r14;
	uint64_t	 r15;
	uint32_t	 trapno;
	uint16_t	 fs;
	uint16_t	 gs;
	uint64_t	 addr;
	uint32_t	 flags;
	uint16_t	 es;
	uint16_t	 ds;
	uint64_t	 err;
	uint64_t	 rip;
	uint64_t	 cs;
	uint64_t	 rflags;
	uint64_t	 rsp;
	uint64_t	 ss;
};
static_assert(offsetof(struct trap_frame, rdi) == FRAME_RDI);
static_assert(offsetof(struct trap_frame, rsi) == FRAME_RSI);
static_assert(offsetof(struct trap_frame, rdx) == FRAME_RDX);
static_assert(offsetof(struct trap_frame, rcx) == FRAME_RCX);
static_assert(offsetof(struct trap_frame, r8) == FRAME_R8);
static_assert(offsetof(struct trap_frame, r9) == FRAME_R9);
static_assert(offsetof(struct trap_frame, rax) == FRAME_RAX);
static_assert(offsetof(struct trap_frame, rbx) == FRAME_RBX);
static_assert(offsetof(struct trap_frame, rbp) == FRAME_RBP);
static_assert(offsetof(struct trap_frame, r10) == FRAME_R10);
static_assert(offsetof(struct trap_frame, r11) == FRAME_R11);
static_assert(offsetof(struct trap_frame, r12) == FRAME_R12);
static_assert(offsetof(struct trap_frame, r13) == FRAME_R13);
static_assert(offsetof(struct trap_frame, r14) == FRAME_R14);
static_assert(offsetof(struct trap_frame, r15) == FRAME_R15);
static_assert(offsetof(struct trap_frame, trapno) == FRAME_TRAPNO);
static_assert(offsetof(struct trap_frame, fs) == FRAME_FS);
static_assert(offsetof(struct trap_frame, gs) == FRAME_GS);
static_assert(offsetof(struct trap_frame, addr) == FRAME_ADDR);
static_assert(offsetof(struct trap_frame, flags) == FRAME_FLAGS);
static_assert(offsetof(struct trap_frame, es) == FRAME_ES);
static_assert(offsetof(struct trap_frame, ds) == FRAME_DS);
static_assert(offsetof(struct trap_frame, err) == FRAME_ERR);
static_assert(offsetof(struct trap_frame, rip) == FRAME_RIP);
static_assert(offsetof(struct trap_frame, cs) == FRAME_CS);
static_assert(offsetof(struct trap_frame, rflags) == FRAME_RFLAGS);
static_assert(offsetof(struct trap_frame, rsp) == FRAME_RSP);
static_assert(offsetof(struct trap_frame, ss) == FRAME_SS);
static_assert(sizeof(struct trap_frame) <= FRAME_SIZE);
#endif
#elif defined(__aarch64__)
#define	FRAME_SP	0
#define	FRAME_LR	8
#define	FRAME_ELR	16
#define	FRAME_SPSR	24
#define	FRAME_ESR	32
#define	FRAME_FAR	40
#define	FRAME_X	48
#define	FRAME_SIZE	288	/* the stack stays aligned to 16 */
#ifndef __ASSEMBLER__
#include <stddef.h>
#include <stdint.h>
struct trap_frame {
	uint64_t	 sp;
	uint64_t	 lr;
	uint64_t	 elr;
	uint64_t	 spsr;
	uint64_t	 esr;
	uint64_t	 far;
	uint64_t	 x[30];
};
static_assert(offsetof(struct trap_frame, sp) == FRAME_SP);
static_assert(offsetof(struct trap_frame, lr) == FRAME_LR);
static_assert(offsetof(struct trap_frame, elr) == FRAME_ELR);
static_assert(offsetof(struct trap_frame, spsr) == FRAME_SPSR);
static_assert(offsetof(struct trap_frame, esr) == FRAME_ESR);
static_assert(offsetof(struct trap_frame, far) == FRAME_FAR);
static_assert(offsetof(struct trap_frame, x) == FRAME_X);
static_assert(sizeof(struct trap_frame) <= FRAME_SIZE);
#endif
#elif defined(__riscv)
#define	FRAME_RA	0
#define	FRAME_SP	8
#define	FRAME_GP	16
#define	FRAME_TP	24
#define	FRAME_T	32
#define	FRAME_S	88
#define	FRAME_A	184
#define	FRAME_SEPC	248
#define	FRAME_SSTATUS	256
#define	FRAME_STVAL	264
#define	FRAME_SCAUSE	272
#define	FRAME_SIZE	288	/* the stack stays aligned to 16 */
#ifndef __ASSEMBLER__
#include <stddef.h>
#include <stdint.h>
struct trap_frame {
	uint64_t	 ra;
	uint64_t	 sp;
	uint64_t	 gp;
	uint64_t	 tp;
	uint64_t	 t[7];
	uint64_t	 s[12];
	uint64_t	 a[8];
	uint64_t	 sepc;
	uint64_t	 sstatus;
	uint64_t	 stval;
	uint64_t	 scause;
};
static_assert(offsetof(struct trap_frame, ra) == FRAME_RA);
static_assert(offsetof(struct trap_frame, sp) == FRAME_SP);
static_assert(offsetof(struct trap_frame, gp) == FRAME_GP);
static_assert(offsetof(struct trap_frame, tp) == FRAME_TP);
static_assert(offsetof(struct trap_frame, t) == FRAME_T);
static_assert(offsetof(struct trap_frame, s) == FRAME_S);
static_assert(offsetof(struct trap_frame, a) == FRAME_A);
static_assert(offsetof(struct trap_frame, sepc) == FRAME_SEPC);
static_assert(offsetof(struct trap_frame, sstatus) == FRAME_SSTATUS);
static_assert(offsetof(struct trap_frame, stval) == FRAME_STVAL);
static_assert(offsetof(struct trap_frame, scause) == FRAME_SCAUSE);
static_assert(sizeof(struct trap_frame) <= FRAME_SIZE);
#endif
#endif
