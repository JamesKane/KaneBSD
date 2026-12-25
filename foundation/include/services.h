/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because these are calls up: the foundation needs them, and a layer above it
 * has them. A C declaration fixes the name and the type for both sides.
 */
#pragma once
#include <stddef.h>
#include <stdint.h>

/* Memory that holds anything, or a null pointer. The alignment is a power of two. */
void *_Nullable memory_allocate(size_t size, size_t alignment);
/* With the size and alignment that were asked for. */
void memory_free(void *_Nonnull memory, size_t size, size_t alignment);

/*
 * Show bytes on the console. The caller holds the console lock, except in a panic.
 */
void console_write(const uint8_t *_Nonnull bytes, size_t count);

/* Memory from `low` up to, and not including, `high`. */
struct memory_range {
	uint64_t low, high;
};

/* The stack that holds `address`, or an empty range when it is in no stack known here. */
struct memory_range stack_of(uint64_t address);

/*
 * Something turned interrupts on again: a lock's release, or the end of a masked section.
 * A thread that should run by now takes over here.
 */
void interrupts_on_again(void);

/*
 * A spin lock of this rank is about to be taken, or was released, with interrupts masked.
 * Panics when the order is broken. Only a debug build calls it.
 */
void lock_check(uint8_t rank, _Bool taken);

/*
 * A panic begins on this CPU, with interrupts masked. True for the first one. False when
 * it is a panic during that one, on the same CPU. On another CPU it does not return.
 */
_Bool panic_begins(void);

/* The report is written. Stops the other CPUs, and does whatever else a panic brings. */
void panic_reported(void);

/*
 * A CPU that was started has arrived: on its stack, with its area and with interrupts
 * masked. It goes on to be scheduled.
 */
_Noreturn void cpu_arrived(void);
