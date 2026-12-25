/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because the read must have a pair in .fixups. The test of address spaces reads pages
 * that other CPUs take away at any moment: probing first and reading then would not do.
 * amd64 and riscv64 have such a read in arch; arm64's only says whether it faulted.
 */
#pragma once
#include <stdint.h>

#ifdef __aarch64__
/* The word at `address`, or ~0 by way of .fixups when reading it faults. */
static inline uint64_t
arm64_test_fetch(uint64_t address)
{
	uint64_t value;

	__asm__ volatile("1:	ldr	%0, [%1]\n"
	    "	b	3f\n"
	    "2:	mov	%0, #-1\n"
	    "3:\n"
	    "	.pushsection .fixups, \"a\", %%progbits\n"
	    "	.balign	8\n"
	    "	.quad	1b, 2b\n"
	    "	.popsection\n"
	    : "=r"(value) : "r"(address) : "memory");
	return (value);
}
#endif
