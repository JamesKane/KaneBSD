# SPDX-License-Identifier: BSD-2-Clause
set(CMAKE_SYSTEM_PROCESSOR aarch64)
set(KANE_C_TRIPLE aarch64-unknown-none-elf)
set(KANE_SWIFT_TRIPLE aarch64-none-none-elf)
set(KANE_C_FLAGS -mgeneral-regs-only)
set(KANE_SWIFT_C_FLAGS ${KANE_C_FLAGS})
# Stock's KERNBASE. The loader puts this address at the start of the memory it chose.
set(KANE_KERNEL_BASE 0xffff000000000000)
