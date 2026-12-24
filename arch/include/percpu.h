/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because assembly reads the structure by offset, and because each accessor must be
 * one asm statement: a thread that is moved between two would read another CPU's data.
 */
#pragma once

#define	PERCPU_SELF			0
#define	PERCPU_THREAD			8
#define	PERCPU_ID			16
#define	PERCPU_HARDWARE_ID_LOW		20
#define	PERCPU_SCRATCH			24
#define	PERCPU_PORT			40
#define	PERCPU_KERNEL_STACK_TOP		48
#define	PERCPU_EMERGENCY_STACK_TOP	56
#define	PERCPU_ON_EMERGENCY_STACK	64
#define	PERCPU_SIZE			72

#ifndef __ASSEMBLER__
#include <stddef.h>
#include <stdint.h>

/*
 * What assembly needs to know about its CPU, and nothing more. A Swift module that keeps
 * something for each CPU has its own array, indexed by `id`.
 */
struct percpu {
	struct percpu	*_Nullable self;
	void		*_Nullable thread;	/* the current one */
	uint32_t	 id;			/* ours, from 0. A CPU that did not start leaves a hole */
	uint32_t	 hardware_id_low;	/* for messages */
	uint64_t	 scratch[2];		/* for the first instructions of a trap */
	uint64_t	*_Nullable port;	/* amd64: the TSS's stack for traps from programs */
	uint64_t	 kernel_stack_top;	/* of the current thread */
	uint64_t	 emergency_stack_top;
	uint64_t	 on_emergency_stack;
};

#define	PERCPU_AT(member, offset) \
	static_assert(offsetof(struct percpu, member) == (offset))
PERCPU_AT(self, PERCPU_SELF);
PERCPU_AT(thread, PERCPU_THREAD);
PERCPU_AT(id, PERCPU_ID);
PERCPU_AT(hardware_id_low, PERCPU_HARDWARE_ID_LOW);
PERCPU_AT(scratch, PERCPU_SCRATCH);
PERCPU_AT(port, PERCPU_PORT);
PERCPU_AT(kernel_stack_top, PERCPU_KERNEL_STACK_TOP);
PERCPU_AT(emergency_stack_top, PERCPU_EMERGENCY_STACK_TOP);
PERCPU_AT(on_emergency_stack, PERCPU_ON_EMERGENCY_STACK);
static_assert(sizeof(struct percpu) == PERCPU_SIZE);
#undef PERCPU_AT

/* This CPU's number. Volatile: the thread may be on another CPU than at the last look. */
static inline uint32_t
percpu_id(void)
{
	uint32_t id;

#if defined(__x86_64__)
	__asm__ volatile("movl %%gs:%c1, %0" : "=r"(id) : "i"(PERCPU_ID));
#elif defined(__aarch64__)
	uint64_t area;

	__asm__ volatile("mrs %1, tpidr_el1; ldr %w0, [%1, %2]" : "=r"(id), "=&r"(area) : "i"(PERCPU_ID));
#elif defined(__riscv)
	__asm__ volatile("lw %0, %1(tp)" : "=r"(id) : "i"(PERCPU_ID));
#endif
	return (id);
}

/*
 * The current thread. Not volatile: it is the same whatever CPU the thread is on, so the
 * compiler may keep it.
 */
static inline void *_Nullable
percpu_thread(void)
{
	void *thread;

#if defined(__x86_64__)
	__asm__("movq %%gs:%c1, %0" : "=r"(thread) : "i"(PERCPU_THREAD));
#elif defined(__aarch64__)
	__asm__("mrs %0, sp_el0" : "=r"(thread));
#elif defined(__riscv)
	__asm__("ld %0, %1(tp)" : "=r"(thread) : "i"(PERCPU_THREAD));
#endif
	return (thread);
}

/* Interrupts are masked. The caller runs as the old thread until it has switched. */
static inline void
percpu_set_thread(void *_Nullable thread, uint64_t stack_top)
{
#if defined(__x86_64__)
	uint64_t *trap_stack;

	__asm__ volatile("movq %0, %%gs:%c1" : : "r"(thread), "i"(PERCPU_THREAD) : "memory");
	__asm__ volatile("movq %0, %%gs:%c1" : : "r"(stack_top), "i"(PERCPU_KERNEL_STACK_TOP) : "memory");
	__asm__ volatile("movq %%gs:%c1, %0" : "=r"(trap_stack) : "i"(PERCPU_PORT));
	*trap_stack = stack_top;
#elif defined(__aarch64__)
	struct percpu *area;

	__asm__ volatile("mrs %0, tpidr_el1" : "=r"(area));
	area->thread = thread;
	area->kernel_stack_top = stack_top;
	__asm__ volatile("msr sp_el0, %0" : : "r"(thread) : "memory");
#elif defined(__riscv)
	__asm__ volatile("sd %0, %1(tp)" : : "r"(thread), "i"(PERCPU_THREAD) : "memory");
	__asm__ volatile("sd %0, %1(tp)" : : "r"(stack_top), "i"(PERCPU_KERNEL_STACK_TOP) : "memory");
#endif
}
#endif /* !__ASSEMBLER__ */
