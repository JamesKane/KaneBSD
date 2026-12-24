/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because assembly calls these functions by name: a C declaration is what
 * fixes the symbol, and Swift's `@implementation` is checked against it.
 */
#pragma once
#include <stdint.h>

/*
 * The stack that entry.S brings. Hidden, so that the address is found relative to the
 * code, and is right wherever the code runs.
 */
extern __attribute__((__visibility__("hidden"))) char boot_stack_bottom[], boot_stack_top[];

static inline uint64_t
boot_stack_low(void)
{
	return ((uint64_t)boot_stack_bottom);
}

static inline uint64_t
boot_stack_high(void)
{
	return ((uint64_t)boot_stack_top);
}

[[noreturn]] void kernel_main(uint64_t metadata, uint64_t kernel_end,
    uint64_t running_at, uint64_t linked_at);
