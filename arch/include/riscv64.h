/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because Swift has no inline assembly, and because a C declaration fixes the names and
 * types of what assembly and Swift share. riscv64 only.
 */
#pragma once

#define	RISCV_SATP_SV39		0x8000000000000000
#define	RISCV_SSTATUS_SIE	0x2
#define	RISCV_SSTATUS_SPIE	0x20
#define	RISCV_SSTATUS_SPP	0x100
/* The FPU's and the vector unit's state. Off: using either is an illegal instruction. */
#define	RISCV_SSTATUS_FS_VS	0x6600
#define	RISCV_SSTATUS_SUM	0x40000

#if defined(__riscv) && !defined(__ASSEMBLER__)
#include <stdint.h>
#include "percpu.h"
#include "start.h"
#include "trapframe.h"

#define	RISCV_HIDDEN	__attribute__((__visibility__("hidden")))

/* Called by trap.S. `overflowed`: the frame is on the emergency stack. */
void trap_enter(struct trap_frame *_Nonnull frame, uint64_t overflowed);

/* The code of the trap entry and exit. A trap inside it is a bug. */
extern RISCV_HIDDEN char riscv_trap_code_start[], riscv_trap_code_end[];
/* Pairs of addresses: where a kernel page fault may happen, and where to go on. */
extern RISCV_HIDDEN const uint64_t fixups_start[], fixups_end[];
/* CPU 0's emergency stack (entry.S). */
extern RISCV_HIDDEN char riscv_emergency_stack_bottom[], riscv_emergency_stack_top[];
/* start.S. The first is on a page of its own, which a start table maps one to one. */
void secondary_start(void);
extern RISCV_HIDDEN uint64_t riscv_start_satp;
extern RISCV_HIDDEN struct start_block riscv_start_block;

static inline uint64_t
riscv_address_of_trap_code_start(void)
{
	return ((uint64_t)riscv_trap_code_start);
}

static inline uint64_t
riscv_address_of_trap_code_end(void)
{
	return ((uint64_t)riscv_trap_code_end);
}

/* Where the fixup table sends `address`, or 0. */
static inline uint64_t
riscv_fixup(uint64_t address)
{
	for (const uint64_t *pair = fixups_start; pair < fixups_end; pair += 2)
		if (pair[0] == address)
			return (pair[1]);
	return (0);
}

static inline uint64_t
riscv_emergency_stack_low(void)
{
	return ((uint64_t)riscv_emergency_stack_bottom);
}

static inline uint64_t
riscv_emergency_stack_high(void)
{
	return ((uint64_t)riscv_emergency_stack_top);
}

static inline uint64_t
riscv_secondary_start_address(void)
{
	return ((uint64_t)&secondary_start);
}

/*
 * The start page was written as data, and another hart is to read it. QEMU does not check
 * the fence.
 */
static inline void
riscv_start_set_satp(uint64_t satp)
{
	riscv_start_satp = satp;
	__asm__ volatile("fence rw, rw" : : : "memory");
}

/* The rest of the block is written before the id that lets a CPU read it. */
static inline void
riscv_start_offer(uint64_t hart, uint64_t stack_top, uint64_t area)
{
	riscv_start_block.stack_top = stack_top;
	riscv_start_block.area = (struct percpu *)area;
	__atomic_store_n(&riscv_start_block.expected, hart, __ATOMIC_RELEASE);
}

/* True when the CPU of that id has not claimed the block, and never will. */
static inline _Bool
riscv_start_withdraw(uint64_t hart)
{
	/* A failed exchange leaves in `hart` what is there: NONE if it was given up before. */
	return (__atomic_compare_exchange_n(&riscv_start_block.expected, &hart, START_NONE, 0,
	    __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE) || hart == START_NONE);
}

static inline uint64_t
riscv_start_expected(void)
{
	return (__atomic_load_n(&riscv_start_block.expected, __ATOMIC_ACQUIRE));
}

struct sbi_result {
	long error;
	long value;
};

/* A call to the firmware (SBI 0.2 and later: it keeps all registers but a0 and a1). */
static inline struct sbi_result
riscv_sbi(unsigned long extension, unsigned long function, unsigned long first,
    unsigned long second, unsigned long third, unsigned long fourth)
{
	register unsigned long a0 __asm__("a0") = first;
	register unsigned long a1 __asm__("a1") = second;
	register unsigned long a2 __asm__("a2") = third;
	register unsigned long a3 __asm__("a3") = fourth;
	register unsigned long a6 __asm__("a6") = function;
	register unsigned long a7 __asm__("a7") = extension;

	__asm__ volatile("ecall" : "+r"(a0), "+r"(a1) : "r"(a2), "r"(a3), "r"(a6), "r"(a7)
	    : "memory");
	return ((struct sbi_result){ (long)a0, (long)a1 });
}

static inline void
riscv_sfence_vma_page(uint64_t address)
{
	__asm__ volatile("sfence.vma %0, zero" : : "r"(address) : "memory");
}

/* Every address and every address space, global entries too. */
static inline void
riscv_sfence_vma_all(void)
{
	__asm__ volatile("sfence.vma" : : : "memory");
}

/*
 * Every address of ASID 0 that is not global. The ASID must be in a register other than
 * x0, which would mean every ASID, and global entries too.
 */
static inline void
riscv_sfence_vma_user(void)
{
	__asm__ volatile("li t0, 0; sfence.vma zero, t0" : : : "t0", "memory");
}

static inline void
riscv_write_satp(uint64_t satp)
{
	__asm__ volatile("csrw satp, %0" : : "r"(satp) : "memory");
}

/* What this hart stored before is what it fetches after. */
static inline void
riscv_fence_i(void)
{
	__asm__ volatile("fence.i" : : : "memory");
}

static inline void
riscv_fence(void)
{
	__asm__ volatile("fence rw, rw" : : : "memory");
}

static inline uint64_t
riscv_read_tp(void)
{
	uint64_t value;

	__asm__ volatile("mv %0, tp" : "=r"(value));
	return (value);
}

/*
 * For the test of programs' tables. SUM lets the kernel load and store in a program's
 * pages. It is off otherwise.
 */
static inline void
riscv_open_user_access(void)
{
	__asm__ volatile("csrs sstatus, %0" : : "r"(RISCV_SSTATUS_SUM) : "memory");
}

static inline void
riscv_close_user_access(void)
{
	__asm__ volatile("csrc sstatus, %0" : : "r"(RISCV_SSTATUS_SUM) : "memory");
}

/* This CPU's flag. Volatile, as every read of what belongs to a CPU. */
static inline uint64_t
riscv_on_emergency_stack(void)
{
	uint64_t value;

	__asm__ volatile("ld %0, %1(tp)" : "=r"(value) : "i"(PERCPU_ON_EMERGENCY_STACK));
	return (value);
}

/* The supervisor timer, where the hart has Sstc. */
static inline void
riscv_write_stimecmp(uint64_t at)
{
	__asm__ volatile("csrw 0x14d, %0" : : "r"(at) : "memory");
}

/*
 * What the tests of image/ArchTest+RISCV64.swift need, with their routines (test.S). The
 * changes of `sie` and `sip` at the end are the drivers' too.
 */
void riscv_test_trap(uint64_t which, uint64_t target, uint64_t *_Nonnull results);
uint64_t riscv_test_fixup(uint64_t address);
uint64_t riscv_test_switch(uint64_t *_Nonnull save_sp, uint64_t new_sp, void *_Nullable previous,
    uint64_t base, void *_Nullable *_Nonnull returned);
void riscv_test_enter_user(uint64_t pc, uint64_t user_sp);
extern RISCV_HIDDEN char riscv_test_user_back[], riscv_test_program[], riscv_test_memory[];
extern RISCV_HIDDEN uint64_t riscv_test_user_return;

static inline uint64_t
riscv_address_of_test_user_back(void)
{
	return ((uint64_t)riscv_test_user_back);
}

static inline uint64_t
riscv_address_of_test_program(void)
{
	return ((uint64_t)riscv_test_program);
}

static inline uint64_t
riscv_address_of_test_memory(void)
{
	return ((uint64_t)riscv_test_memory);
}

static inline uint64_t
riscv_read_test_user_return(void)
{
	return (riscv_test_user_return);
}

/* `bits`: 1 is the software interrupt, 5 the timer. */
static inline void
riscv_enable_interrupt(unsigned bit)
{
	__asm__ volatile("csrs sie, %0" : : "r"(1UL << bit) : "memory");
}

static inline void
riscv_raise_software_interrupt(void)
{
	__asm__ volatile("csrsi sip, 2" : : : "memory");
}

static inline void
riscv_clear_software_interrupt(void)
{
	__asm__ volatile("csrci sip, 2" : : : "memory");
}
#endif
