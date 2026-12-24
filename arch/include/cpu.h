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

/* A counter that runs from reset. */
static inline uint64_t
cpu_counter(void)
{
#if defined(__x86_64__)
	uint32_t low, high;

	__asm__ volatile("rdtsc" : "=a"(low), "=d"(high));
	return ((uint64_t)high << 32 | low);
#elif defined(__aarch64__)
	uint64_t value;

	__asm__ volatile("mrs %0, cntvct_el0" : "=r"(value));
	return (value);
#elif defined(__riscv)
	uint64_t value;

	__asm__ volatile("rdtime %0" : "=r"(value));
	return (value);
#endif
}

/* The address that the function this is inlined into returns to. */
__attribute__((__always_inline__)) static inline uint64_t
cpu_return_address(void)
{
	return ((uint64_t)__builtin_return_address(0));
}

/* What the compiler's stack check compares with (arch/stack_guard.c). */
extern uintptr_t __stack_chk_guard;

/*
 * A function that is running while the guard changes must never return: its check would
 * fail. So this is only ever inlined into one that does not.
 */
__attribute__((__always_inline__, __no_stack_protector__)) static inline void
cpu_set_stack_guard(uint64_t value)
{
	__stack_chk_guard = value;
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

/*
 * Interrupts are masked, and are so again afterwards. Turns them on and waits for one: an
 * interrupt that was sent before ends the wait, so none is slept through. On amd64 `sti`
 * takes effect after the next instruction. Elsewhere `wfi` ends for an interrupt that is
 * masked, which is then taken in between.
 */
static inline void
cpu_idle_wait(void)
{
#if defined(__x86_64__)
	__asm__ volatile("sti; hlt; cli" : : : "memory");
#elif defined(__aarch64__)
	__asm__ volatile("dsb sy; wfi; msr daifclr, #3; isb; msr daifset, #3" : : : "memory");
#elif defined(__riscv)
	__asm__ volatile("wfi; csrsi sstatus, 2; csrci sstatus, 2" : : : "memory");
#endif
}

/*
 * Device registers. Each access happens once, at the size it says. Between two registers of
 * one device the order is kept. Against ordinary memory only `device_barrier` orders them.
 */
#define	DEVICE_ACCESS(bits)						\
static inline uint##bits##_t						\
device_read##bits(uint64_t address)					\
{									\
	return (*(volatile uint##bits##_t *)address);			\
}									\
static inline void							\
device_write##bits(uint64_t address, uint##bits##_t value)		\
{									\
	*(volatile uint##bits##_t *)address = value;			\
}
DEVICE_ACCESS(8)
DEVICE_ACCESS(16)
DEVICE_ACCESS(32)
DEVICE_ACCESS(64)
#undef DEVICE_ACCESS

/* What was written before, to memory or to a device, is done before what comes after. */
static inline void
device_barrier(void)
{
#if defined(__x86_64__)
	/* A write of the APIC's MSRs waits for no `mfence` alone (Intel SDM 3, 11.12.3). */
	__asm__ volatile("mfence; lfence" : : : "memory");
#elif defined(__aarch64__)
	__asm__ volatile("dsb sy" : : : "memory");
#elif defined(__riscv)
	__asm__ volatile("fence iorw, iorw" : : : "memory");
#endif
}

#if defined(__riscv)
static inline void
riscv_disable_each_interrupt(void)
{
	__asm__ volatile("csrw sie, zero" : : : "memory");
}
#endif
