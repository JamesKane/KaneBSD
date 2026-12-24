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
void memory_free(void *_Nonnull memory, size_t size);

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
