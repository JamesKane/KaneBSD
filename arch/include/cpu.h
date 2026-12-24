/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because Swift has no inline assembly. A `static inline` function here is
 * inlined into its Swift caller, so an instruction costs one instruction.
 */
#pragma once

/* Stop this CPU until something wakes it. */
static inline void
cpu_wait(void)
{
#if defined(__x86_64__)
	__asm__ volatile("hlt");
#elif defined(__aarch64__) || defined(__riscv)
	__asm__ volatile("wfi");
#else
#error "No port for this ISA"
#endif
}
