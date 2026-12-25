/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because Swift has no inline assembly, and because assembly and Swift share these
 * constants and symbols.
 */
#pragma once

/* MAIR_EL1's indexes, which the boot code and ARM64PageTable must agree on. */
#define	MAIR_DEVICE		0	/* device nGnRE */
#define	MAIR_NORMAL		1	/* write-back */
#define	MAIR_NONCACHED		2
#define	MAIR_VALUE		0x44ff04

/* What trap_enter is told: the vector's number, from 0 to 15, or one of these. */
#define	TRAP_STACK_OVERFLOW	16
#define	TRAP_STACK_MISALIGNED	17

#if !defined(__ASSEMBLER__) && defined(__aarch64__)
#include <stdint.h>
#include "percpu.h"
#include "start.h"
#include "trapframe.h"

#define	HIDDEN	__attribute__((__visibility__("hidden")))

void trap_enter(struct trap_frame *_Nonnull frame, uint64_t kind, uint64_t on_emergency_stack);

extern HIDDEN char arm64_emergency_stack_bottom[], arm64_emergency_stack_top[];
extern HIDDEN const uint64_t fixups_start[], fixups_end[];
extern HIDDEN char arm64_start_page[];
extern HIDDEN uint64_t arm64_start_constants[];
extern HIDDEN struct start_block arm64_start_block;
HIDDEN void secondary_start(void);

static inline uint64_t
arm64_emergency_stack_low(void)
{
	return ((uint64_t)arm64_emergency_stack_bottom);
}

static inline uint64_t
arm64_emergency_stack_high(void)
{
	return ((uint64_t)arm64_emergency_stack_top);
}

/* The pair at `index` of the .fixups section: false past its end. */
static inline _Bool
arm64_fixup(uint64_t index, uint64_t *_Nonnull from, uint64_t *_Nonnull to)
{
	if (index >= (uint64_t)(fixups_end - fixups_start) / 2)
		return (0);
	*from = fixups_start[2 * index];
	*to = fixups_start[2 * index + 1];
	return (1);
}

static inline uint64_t
arm64_secondary_entry(void)
{
	return ((uint64_t)&secondary_start);
}

static inline uint64_t
arm64_start_page_address(void)
{
	return ((uint64_t)arm64_start_page);
}

/*
 * PAR_EL1 after a translation of `address` as the kernel reads it. With VHE this is the
 * EL2&0 regime. Masked, so that nothing else uses PAR_EL1 in between.
 */
static inline uint64_t
arm64_translate(uint64_t address)
{
	uint64_t daif, result;

	__asm__ volatile("mrs %0, daif; msr daifset, #3; at s1e1r, %2; isb; mrs %1, par_el1; msr daif, %0"
	    : "=&r"(daif), "=&r"(result) : "r"(address) : "memory");
	return (result);
}

static inline uint64_t
arm64_memory_features(void)
{
	uint64_t value;

	__asm__ volatile("mrs %0, id_aa64mmfr0_el1" : "=r"(value));
	return (value);
}

/*
 * Barriers and TLB maintenance. With VHE these forms act on EL2's own translations. QEMU
 * checks none of the order that the callers keep.
 */
#define	ARM64_OP(name, instruction)					\
static inline void							\
arm64_##name(void)							\
{									\
	__asm__ volatile(instruction : : : "memory");			\
}
ARM64_OP(dsb_ishst, "dsb ishst")
ARM64_OP(dsb_nshst, "dsb nshst")
ARM64_OP(dsb_ish, "dsb ish")
ARM64_OP(dsb_nsh, "dsb nsh")
ARM64_OP(isb, "isb")
ARM64_OP(tlbi_all_here, "tlbi vmalle1")
ARM64_OP(tlbi_all_shared, "tlbi vmalle1is")
#undef ARM64_OP

/* All that is not global, of ASID 0, on this CPU. */
static inline void
arm64_tlbi_user_here(void)
{
	__asm__ volatile("tlbi aside1, xzr" : : : "memory");
}

/* The same on every CPU of the inner shareable domain. */
static inline void
arm64_tlbi_user_shared(void)
{
	__asm__ volatile("tlbi aside1is, xzr" : : : "memory");
}

/* TTBR0, which has a program's root. The walker sees what was written before. */
static inline void
arm64_set_user_root(uint64_t root)
{
	__asm__ volatile("dsb ishst; msr ttbr0_el1, %0; isb" : : "r"(root) : "memory");
}

/* start.S: the table that TTBR0 has while there is no program. */
extern HIDDEN char arm64_empty_table[];

static inline uint64_t
arm64_empty_root(void)
{
	return (arm64_translate((uint64_t)arm64_empty_table) & 0x0000fffffffff000);
}

static inline uint64_t
arm64_cache_type(void)
{
	uint64_t value;

	__asm__ volatile("mrs %0, ctr_el0" : "=r"(value));
	return (value);
}

static inline void
arm64_dc_cvau(uint64_t address)
{
	__asm__ volatile("dc cvau, %0" : : "r"(address) : "memory");
}

static inline void
arm64_ic_ivau(uint64_t address)
{
	__asm__ volatile("ic ivau, %0" : : "r"(address) : "memory");
}

static inline void
arm64_ic_all_shared(void)
{
	__asm__ volatile("ic ialluis" : : : "memory");
}

/* `operand` is bits 55:12 of the address. All address spaces, and the walk's caches. */
static inline void
arm64_tlbi_page_here(uint64_t operand)
{
	__asm__ volatile("tlbi vaae1, %0" : : "r"(operand) : "memory");
}

static inline void
arm64_tlbi_page_shared(uint64_t operand)
{
	__asm__ volatile("tlbi vaae1is, %0" : : "r"(operand) : "memory");
}

/* SMCCC: x4 to x17 need not survive the call. */
static inline int64_t
arm64_firmware_call(_Bool use_smc, uint64_t function, uint64_t first, uint64_t second, uint64_t third)
{
	register uint64_t x0 __asm__("x0") = function;
	register uint64_t x1 __asm__("x1") = first;
	register uint64_t x2 __asm__("x2") = second;
	register uint64_t x3 __asm__("x3") = third;

	if (use_smc)
		__asm__ volatile("smc #0" : "+r"(x0), "+r"(x1), "+r"(x2), "+r"(x3) : : "x4", "x5",
		    "x6", "x7", "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15", "x16", "x17", "memory");
	else
		__asm__ volatile("hvc #0" : "+r"(x0), "+r"(x1), "+r"(x2), "+r"(x3) : : "x4", "x5",
		    "x6", "x7", "x8", "x9", "x10", "x11", "x12", "x13", "x14", "x15", "x16", "x17", "memory");
	return ((int64_t)x0);
}

/*
 * The start page's constants are read with the MMU off, so they are cleaned to memory.
 * QEMU has no caches, and would not notice if they were not.
 */
static inline void
arm64_set_start_roots(uint64_t user_root, uint64_t kernel_root)
{
	arm64_start_constants[0] = user_root;
	arm64_start_constants[1] = kernel_root;
	__asm__ volatile("dc civac, %0; dc civac, %1; dsb sy" : :
	    "r"(&arm64_start_constants[0]), "r"(&arm64_start_constants[1]) : "memory");
}

/* The id last: a CPU that claims the block sees the rest. */
static inline void
arm64_start_offer(uint64_t hardware_id, uint64_t stack_top, struct percpu *_Nonnull area)
{
	arm64_start_block.stack_top = stack_top;
	arm64_start_block.area = area;
	__atomic_store_n(&arm64_start_block.expected, hardware_id, __ATOMIC_RELEASE);
}

/* True when the CPU had not claimed the block, and now never will. */
static inline _Bool
arm64_start_take_back(uint64_t hardware_id)
{
	/* A failed exchange leaves in `hardware_id` what is there: NONE if it was given up before. */
	return (__atomic_compare_exchange_n(&arm64_start_block.expected, &hardware_id, START_NONE, 0,
	    __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE) || hardware_id == START_NONE);
}

static inline uint64_t
arm64_start_expected(void)
{
	return (__atomic_load_n(&arm64_start_block.expected, __ATOMIC_ACQUIRE));
}

/*
 * What the test at boot uses (image/ArchTest+ARM64.swift), from here on. The registers
 * of the interrupt controller and the timers are the drivers' too. The first are the
 * routines of probe.S.
 */
void arm64_probe_breakpoint(uint64_t *_Nonnull in, uint64_t *_Nonnull out);
void arm64_probe_undefined(uint64_t *_Nonnull in, uint64_t *_Nonnull out);
void arm64_probe_system_call(uint64_t *_Nonnull in, uint64_t *_Nonnull out);
void arm64_probe_user_trip(uint64_t *_Nonnull in, uint64_t *_Nonnull out);
void arm64_probe_read(uint64_t *_Nonnull in, uint64_t *_Nonnull out);
void arm64_probe_write(uint64_t *_Nonnull in, uint64_t *_Nonnull out);
void arm64_probe_execute(uint64_t *_Nonnull in, uint64_t *_Nonnull out);
void arm64_probe_exclusive(uint64_t *_Nonnull in, uint64_t *_Nonnull out);
void arm64_probe_illegal_state(uint64_t *_Nonnull in, uint64_t *_Nonnull out);
void arm64_probe_step(uint64_t *_Nonnull in, uint64_t *_Nonnull out);
void arm64_probe_interrupt(uint64_t *_Nonnull in, uint64_t *_Nonnull out);

enum arm64_probe {
	PROBE_BREAKPOINT,
	PROBE_UNDEFINED,
	PROBE_SYSTEM_CALL,
	PROBE_USER_TRIP,
	PROBE_READ,
	PROBE_WRITE,
	PROBE_EXECUTE,
	PROBE_EXCLUSIVE,
	PROBE_ILLEGAL_STATE,
	PROBE_STEP,
	PROBE_INTERRUPT,
};

static inline void
arm64_run_probe(enum arm64_probe probe, uint64_t *_Nonnull in, uint64_t *_Nonnull out)
{
	switch (probe) {
	case PROBE_BREAKPOINT:
		arm64_probe_breakpoint(in, out);
		break;
	case PROBE_UNDEFINED:
		arm64_probe_undefined(in, out);
		break;
	case PROBE_SYSTEM_CALL:
		arm64_probe_system_call(in, out);
		break;
	case PROBE_USER_TRIP:
		arm64_probe_user_trip(in, out);
		break;
	case PROBE_READ:
		arm64_probe_read(in, out);
		break;
	case PROBE_WRITE:
		arm64_probe_write(in, out);
		break;
	case PROBE_EXECUTE:
		arm64_probe_execute(in, out);
		break;
	case PROBE_EXCLUSIVE:
		arm64_probe_exclusive(in, out);
		break;
	case PROBE_ILLEGAL_STATE:
		arm64_probe_illegal_state(in, out);
		break;
	case PROBE_STEP:
		arm64_probe_step(in, out);
		break;
	case PROBE_INTERRUPT:
		arm64_probe_interrupt(in, out);
		break;
	}
}

/* How many of x19 to x29 did not come back. */
uint64_t arm64_switch_probe(uint64_t *_Nonnull save_sp, uint64_t new_sp, void *_Nullable previous,
    uint64_t seed, uint64_t *_Nonnull returned);
/* Loads from `address`: 0, or 1 when that faulted and .fixups took it on. */
uint64_t arm64_fixup_probe(uint64_t address);

extern HIDDEN char arm64_user_page[], arm64_test_pages[], arm64_test_stacks[];

static inline uint64_t
arm64_user_page_address(void)
{
	return ((uint64_t)arm64_user_page);
}

/* 24 zeroed pages. */
static inline uint64_t
arm64_test_page(uint64_t index)
{
	return ((uint64_t)arm64_test_pages + 4096 * index);
}

/* Slots of 32 KiB like every stack's, five of them: the upper half of each is for use. */
static inline uint64_t
arm64_test_stack_top(uint64_t index)
{
	return ((uint64_t)arm64_test_stacks + 32768 * (index + 1));
}

static inline uint64_t
arm64_boot_guard(uint64_t index)
{
	extern HIDDEN char boot_stack_bottom[], boot_stack_top[];

	/* CPU 0's stack, its emergency stack and its area: a slot each, one after another. */
	return ((uint64_t)boot_stack_bottom - 16384 + 32768 * index);
}

#define	TEST_READER(name, instruction)					\
static inline uint64_t							\
arm64_read_##name(void)							\
{									\
	uint64_t value;							\
									\
	__asm__ volatile(instruction : "=r"(value));			\
	return (value);							\
}
TEST_READER(sp_el0, "mrs %0, sp_el0")
TEST_READER(tpidr_el1, "mrs %0, tpidr_el1")
TEST_READER(ttbr1, "mrs %0, ttbr1_el1")
TEST_READER(mpidr, "mrs %0, mpidr_el1")
TEST_READER(frequency, "mrs %0, cntfrq_el0")
/* The GIC's CPU interface: ICC_SRE_EL1, ICC_PMR_EL1, ICC_IGRPEN1_EL1, ICC_IAR1_EL1. */
TEST_READER(icc_sre, "mrs %0, S3_0_C12_C12_5")
TEST_READER(icc_pmr, "mrs %0, S3_0_C4_C6_0")
TEST_READER(icc_igrpen1, "mrs %0, S3_0_C12_C12_7")
TEST_READER(icc_iar1, "mrs %0, S3_0_C12_C12_0")
TEST_READER(icc_iar0, "mrs %0, S3_0_C12_C8_0")
TEST_READER(icc_sre_el2, "mrs %0, S3_4_C12_C9_5")
/* The counter is not read ahead of what comes before. */
TEST_READER(counter_ordered, "isb; mrs %0, cntvct_el0")
#undef TEST_READER

#define	TEST_WRITER(name, instruction)					\
static inline void							\
arm64_write_##name(uint64_t value)					\
{									\
	__asm__ volatile(instruction "; isb" : : "r"(value) : "memory");	\
}
TEST_WRITER(mdscr, "msr mdscr_el1, %0")
TEST_WRITER(icc_sre, "msr S3_0_C12_C12_5, %0")
TEST_WRITER(icc_pmr, "msr S3_0_C4_C6_0, %0")
TEST_WRITER(icc_igrpen1, "msr S3_0_C12_C12_7, %0")
TEST_WRITER(icc_eoir1, "msr S3_0_C12_C12_1, %0")
/* ICC_SGI1R_EL1: what was written is seen by the CPU that gets the interrupt. */
TEST_WRITER(icc_sgi1r, "dsb ishst; msr S3_0_C12_C11_5, %0")
/* ICC_BPR1_EL1, ICC_CTLR_EL1, ICC_SRE_EL2, ICC_EOIR0_EL1. */
TEST_WRITER(icc_bpr1, "msr S3_0_C12_C12_3, %0")
TEST_WRITER(icc_ctlr, "msr S3_0_C12_C12_4, %0")
TEST_WRITER(icc_sre_el2, "msr S3_4_C12_C9_5, %0")
TEST_WRITER(icc_eoir0, "msr S3_0_C12_C8_1, %0")
/* The timers. With VHE at EL2, the `cntp` names reach the EL2 physical timer. */
TEST_WRITER(cntp_ctl, "msr cntp_ctl_el0, %0")
TEST_WRITER(cntp_cval, "msr cntp_cval_el0, %0")
TEST_WRITER(cntv_ctl, "msr cntv_ctl_el0, %0")
TEST_WRITER(cntv_cval, "msr cntv_cval_el0, %0")
#undef TEST_WRITER

/*
 * For the test of programs' tables. PAN, where the CPU has it, forbids the kernel's loads
 * and stores of a program's pages; it is turned off, and put back.
 */
static inline uint64_t
arm64_open_user_access(void)
{
	uint64_t features, pan;

	__asm__ volatile("mrs %0, id_aa64mmfr1_el1" : "=r"(features));
	if ((features >> 20 & 0xf) == 0)
		return (0);
	/* PSTATE.PAN, by its name in the system registers, which needs no newer assembler. */
	__asm__ volatile("mrs %0, S3_0_C4_C2_3" : "=r"(pan));
	__asm__ volatile("msr S3_0_C4_C2_3, xzr" : : : "memory");
	return (pan);
}

static inline void
arm64_close_user_access(uint64_t pan)
{
	if (pan != 0)
		__asm__ volatile("msr S3_0_C4_C2_3, %0" : : "r"(pan) : "memory");
}

/* PAR_EL1 after a translation of `address` as a program reads it, and as it writes it. */
static inline uint64_t
arm64_translate_user(uint64_t address, _Bool is_write)
{
	uint64_t daif, result;

	__asm__ volatile("mrs %0, daif; msr daifset, #3" : "=r"(daif) : : "memory");
	if (is_write)
		__asm__ volatile("at s1e0w, %0" : : "r"(address) : "memory");
	else
		__asm__ volatile("at s1e0r, %0" : : "r"(address) : "memory");
	__asm__ volatile("isb; mrs %0, par_el1" : "=r"(result) : : "memory");
	__asm__ volatile("msr daif, %0" : : "r"(daif) : "memory");
	return (result);
}

/* Another user half. Nothing else runs on this CPU that would use the old one. */
static inline void
arm64_write_ttbr0(uint64_t root)
{
	__asm__ volatile("dsb ishst; msr ttbr0_el1, %0; isb; tlbi vmalle1; dsb nsh; isb" : :
	    "r"(root) : "memory");
}

/* IRQ and FIQ, as interrupts_mask() takes both. */
static inline void
arm64_interrupts_on(void)
{
	__asm__ volatile("msr daifclr, #3; isb" : : : "memory");
}

static inline void
arm64_interrupts_off(void)
{
	__asm__ volatile("msr daifset, #3" : : : "memory");
}

static inline uint32_t
arm64_read_register(uint64_t address)
{
	uint32_t value = *(volatile uint32_t *)address;

	__asm__ volatile("dsb sy" : : : "memory");
	return (value);
}

static inline void
arm64_write_register(uint64_t address, uint32_t value)
{
	*(volatile uint32_t *)address = value;
	__asm__ volatile("dsb sy" : : : "memory");
}

#undef HIDDEN
#endif
