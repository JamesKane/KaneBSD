/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because Swift cannot name a symbol of assembly's. For the call tests.
 */
#pragma once
#include <stdint.h>

extern const uint8_t calls_program[] __attribute__((__visibility__("hidden")));
extern const uint8_t calls_program_end[] __attribute__((__visibility__("hidden")));
extern const uint8_t calls_transcript[] __attribute__((__visibility__("hidden")));
extern const uint8_t calls_transcript_end[] __attribute__((__visibility__("hidden")));

static inline uint64_t
calls_program_address(void)
{
	return ((uint64_t)calls_program);
}

static inline uint64_t
calls_program_size(void)
{
	return ((uint64_t)(calls_program_end - calls_program));
}

static inline uint64_t
calls_transcript_address(void)
{
	return ((uint64_t)calls_transcript);
}

static inline uint64_t
calls_transcript_size(void)
{
	return ((uint64_t)(calls_transcript_end - calls_transcript));
}
