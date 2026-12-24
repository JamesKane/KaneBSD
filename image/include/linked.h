/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because Swift cannot name a symbol of the linker script's. For the crash dump.
 */
#pragma once
#include <stdint.h>

extern const char kane_build_id[] __attribute__((__visibility__("hidden")));

/* The 20 bytes of the build ID. */
static inline uint64_t
linked_build_id(void)
{
	/* The note's header: two sizes and a type, and the name "GNU". */
	return ((uint64_t)kane_build_id + 16);
}
