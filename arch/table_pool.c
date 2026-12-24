/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because Swift cannot align a global to a page.
 */
#include "entry.h"

/* The first page tables, before there are frames to take them from. In .bss. */
__attribute__((__aligned__(4096))) char table_pool[TABLE_POOL_PAGES * 4096];
