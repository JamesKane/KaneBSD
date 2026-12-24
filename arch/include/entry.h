/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because assembly calls these functions by name: a C declaration is what
 * fixes the symbol, and Swift's `@implementation` is checked against it.
 */
#pragma once
#include <stdint.h>

[[noreturn]] void kernel_main(uint64_t metadata, uint64_t kernel_end,
    uint64_t running_at, uint64_t linked_at);
