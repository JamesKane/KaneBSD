/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because Swift has no inline assembly. On the build machine, where only the
 * tests run, a program may not mask interrupts, and the functions do nothing.
 */
#pragma once
#include <stdint.h>

/* Mask interrupts on this CPU. Returns what `interrupts_restore` needs. */
static inline uint64_t
interrupts_mask(void)
{
	uint64_t state = 0;

#if defined(__linux__)
#elif defined(__x86_64__)
	__asm__ volatile("pushfq; popq %0; cli" : "=r"(state) : : "memory");
#elif defined(__aarch64__)
	/* IRQ and FIQ, as FreeBSD's intr_disable(). */
	__asm__ volatile("mrs %0, daif; msr daifset, #3" : "=r"(state) : : "memory");
#elif defined(__riscv)
	__asm__ volatile("csrrci %0, sstatus, 2" : "=r"(state) : : "memory");
#else
#error "No port for this ISA"
#endif
	return (state);
}

/* Put the mask back to what it was when `state` was returned. */
static inline void
interrupts_restore(uint64_t state)
{
#if defined(__linux__)
	(void)state;
#elif defined(__x86_64__)
	if ((state & 0x200) != 0)
		__asm__ volatile("sti" : : : "memory");
#elif defined(__aarch64__)
	__asm__ volatile("msr daif, %0" : : "r"(state) : "memory");
#elif defined(__riscv)
	__asm__ volatile("csrs sstatus, %0" : : "r"(state & 2) : "memory");
#endif
}

/* Whether interrupts were on when `interrupts_mask` returned `state`. */
static inline _Bool
interrupts_were_on(uint64_t state)
{
#if defined(__linux__)
	(void)state;
	return (0);
#elif defined(__x86_64__)
	return ((state & 0x200) != 0);
#elif defined(__aarch64__)
	return ((state & 0xc0) == 0);
#elif defined(__riscv)
	return ((state & 2) != 0);
#endif
}

static inline _Bool
interrupts_masked(void)
{
#if defined(__linux__)
	return (0);
#elif defined(__x86_64__)
	uint64_t flags;

	__asm__ volatile("pushfq; popq %0" : "=r"(flags) : : "memory");
	return ((flags & 0x200) == 0);
#elif defined(__aarch64__)
	uint64_t daif;

	__asm__ volatile("mrs %0, daif" : "=r"(daif) : : "memory");
	return ((daif & 0xc0) == 0xc0);
#elif defined(__riscv)
	uint64_t sstatus;

	__asm__ volatile("csrr %0, sstatus" : "=r"(sstatus) : : "memory");
	return ((sstatus & 2) == 0);
#endif
}

/* Stop this CPU until something wakes it. With interrupts masked, a loop of these halts it. */
static inline void
processor_wait(void)
{
#if defined(__linux__)
#elif defined(__x86_64__)
	__asm__ volatile("hlt");
#elif defined(__aarch64__) || defined(__riscv)
	__asm__ volatile("wfi");
#endif
}

/* The frame pointer of the function this is inlined into. */
__attribute__((__always_inline__)) static inline uint64_t
processor_frame(void)
{
	return ((uint64_t)__builtin_frame_address(0));
}

/* Tell the CPU that this is a loop that waits for another one. */
static inline void
processor_pause(void)
{
#if defined(__x86_64__)
	__asm__ volatile("pause");
#elif defined(__aarch64__)
	__asm__ volatile("yield");
#elif defined(__riscv)
	/* `pause`. A CPU without Zihintpause takes it for a fence that does nothing. */
	__asm__ volatile(".4byte 0x0100000f");
#endif
}
