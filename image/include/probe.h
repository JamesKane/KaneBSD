/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because Swift cannot name a symbol of assembly's. For the test of execve.
 */
#pragma once
#include <stdint.h>

extern const uint8_t probe_program[] __attribute__((__visibility__("hidden")));
extern const uint8_t probe_program_end[] __attribute__((__visibility__("hidden")));
extern const uint8_t probe_transcript[] __attribute__((__visibility__("hidden")));
extern const uint8_t probe_transcript_end[] __attribute__((__visibility__("hidden")));

static inline uint64_t
probe_program_address(void)
{
	return ((uint64_t)probe_program);
}

static inline uint64_t
probe_program_size(void)
{
	return ((uint64_t)(probe_program_end - probe_program));
}

static inline uint64_t
probe_transcript_address(void)
{
	return ((uint64_t)probe_transcript);
}

static inline uint64_t
probe_transcript_size(void)
{
	return ((uint64_t)(probe_transcript_end - probe_transcript));
}
