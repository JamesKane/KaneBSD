/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because assembly reads it by offset. docs/lld/kernel-layout.md, Starting a CPU.
 */
#pragma once

#define	START_EXPECTED	0
#define	START_STACK_TOP	8
#define	START_AREA	16

/* Values of `expected` that are no hardware id. */
#define	START_NONE	0xffffffffffffffff
#define	START_ARRIVED	0xfffffffffffffffe

#ifndef __ASSEMBLER__
#include <stddef.h>
#include <stdint.h>
#include "percpu.h"

/*
 * What a CPU that starts is given. It exchanges its own hardware id in `expected` for
 * START_ARRIVED before it reads the rest, and halts if that fails. CPU 0 exchanges the same
 * id for START_NONE when it stops waiting. So one of the two has the block.
 */
struct start_block {
	uint64_t	 expected;
	uint64_t	 stack_top;
	struct percpu	*_Nullable area;
};
static_assert(offsetof(struct start_block, expected) == START_EXPECTED);
static_assert(offsetof(struct start_block, stack_top) == START_STACK_TOP);
static_assert(offsetof(struct start_block, area) == START_AREA);

/* Where secondary_start goes on in Swift: on its stack, with its area, interrupts masked. */
[[noreturn]] void secondary_main(struct percpu *_Nonnull area);
#endif
