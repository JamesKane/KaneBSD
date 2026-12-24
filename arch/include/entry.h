/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because assembly calls these functions by name: a C declaration is what
 * fixes the symbol, and Swift's `@implementation` is checked against it.
 */
#pragma once

[[noreturn]] void kernel_main(void);
