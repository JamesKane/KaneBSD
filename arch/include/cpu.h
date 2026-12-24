/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because Swift has no inline assembly. A `static inline` function here is
 * inlined into its Swift caller, so an instruction costs one instruction.
 */
#pragma once
#include <stdint.h>

/* Stop this CPU until something wakes it. */
static inline void
cpu_wait(void)
{
#if defined(__x86_64__)
	__asm__ volatile("hlt");
#elif defined(__aarch64__) || defined(__riscv)
	__asm__ volatile("wfi");
#else
#error "No port for this ISA"
#endif
}

#define CPU_READER(name, instruction)					\
static inline uint64_t							\
cpu_read_##name(void)							\
{									\
	uint64_t value;							\
									\
	__asm__ volatile(instruction : "=r"(value));			\
	return (value);							\
}

#if defined(__x86_64__)
CPU_READER(cr0, "movq %%cr0, %0")
CPU_READER(cr3, "movq %%cr3, %0")
CPU_READER(cr4, "movq %%cr4, %0")

static inline uint64_t
cpu_read_efer(void)
{
	uint32_t low, high;

	__asm__ volatile("rdmsr" : "=a"(low), "=d"(high) : "c"(0xc0000080));
	return ((uint64_t)high << 32 | low);
}
#elif defined(__aarch64__)
CPU_READER(currentel, "mrs %0, CurrentEL")
CPU_READER(sctlr_el1, "mrs %0, sctlr_el1")
CPU_READER(sctlr_el2, "mrs %0, sctlr_el2")
CPU_READER(ttbr0_el1, "mrs %0, ttbr0_el1")
CPU_READER(ttbr0_el2, "mrs %0, ttbr0_el2")
CPU_READER(tcr_el1, "mrs %0, tcr_el1")
CPU_READER(tcr_el2, "mrs %0, tcr_el2")
#elif defined(__riscv)
CPU_READER(satp, "csrr %0, satp")
CPU_READER(sstatus, "csrr %0, sstatus")
#endif
#undef CPU_READER

#if defined(__riscv)
static inline void
riscv_disable_each_interrupt(void)
{
	__asm__ volatile("csrw sie, zero" : : : "memory");
}
#endif
