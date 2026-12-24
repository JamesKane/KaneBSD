/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because these are assembly, and a C declaration fixes their names and types.
 * docs/lld/kernel-layout.md, Switching, and The switch is one routine.
 */
#pragma once
#include <stdint.h>

/*
 * Leaves the running thread and goes on with another. The registers that a function must
 * preserve are pushed on the stack, and the stack pointer is written to *save_sp, which is
 * the top word of the stack that is left. `new_sp` is what was written there for the other.
 * Interrupts are masked. Returns, on the new stack, `previous` of whoever switched to it.
 */
void *_Nullable context_switch(uint64_t *_Nonnull save_sp, uint64_t new_sp, void *_Nullable previous);

/*
 * Prepares a new stack, so that the first switch to it calls entry(left, argument), where
 * `left` is the thread that was left. `entry` does not return. Returns the `new_sp` for that
 * switch. The top word stays free for `save_sp`.
 */
uint64_t thread_prepare(uint64_t stack_top, void (*_Nonnull entry)(void *_Nullable left, uint64_t argument),
    uint64_t argument);

/*
 * Changes the kernel's half to other page tables, whose root is at this physical address.
 * The code, the data and the stack that are in use must be mapped there at the same
 * addresses. Interrupts are masked, and no other CPU runs.
 */
void table_switch(uint64_t root_physical);
