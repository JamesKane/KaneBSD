/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because the compiler refers to this variable by name from every function that it
 * protects, and Swift cannot give a variable a name of our choice.
 */
#include <stdint.h>

/*
 * The value until the kernel seeds it, early in kernel_main. The low byte is zero on
 * purpose: a string that overruns cannot write it back.
 */
uintptr_t __stack_chk_guard = 0x9c3d5f1e7a2b4600;
