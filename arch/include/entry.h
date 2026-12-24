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

/* The first byte of the image, and of its code and its writable data, and its end. */
extern __attribute__((__visibility__("hidden"))) char kernel_base[], kernel_text_start[],
    kernel_data_start[], kernel_image_end[];

static inline uint64_t
kernel_image_start(void)
{
	return ((uint64_t)kernel_base);
}

static inline uint64_t
kernel_image_text(void)
{
	return ((uint64_t)kernel_text_start);
}

static inline uint64_t
kernel_image_data(void)
{
	return ((uint64_t)kernel_data_start);
}

static inline uint64_t
kernel_image_limit(void)
{
	return ((uint64_t)kernel_image_end);
}

/* table_pool.c: pages for the page tables that are made before there are frames. */
#define	TABLE_POOL_PAGES	256

extern __attribute__((__visibility__("hidden"))) char table_pool[];

static inline uint64_t
table_pool_address(void)
{
	return ((uint64_t)table_pool);
}

/*
 * `metadata` is an address that can be read. `kernel_end` is the end of what the loader
 * wrote, or 0 where only the metadata has it. `image_physical` is where the first byte of
 * the image is in memory.
 */
[[noreturn]] void kernel_main(uint64_t metadata, uint64_t kernel_end,
    uint64_t image_physical);
