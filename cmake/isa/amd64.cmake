# SPDX-License-Identifier: BSD-2-Clause
set(CMAKE_SYSTEM_PROCESSOR x86_64)
set(KANE_C_TRIPLE x86_64-unknown-none-elf)
set(KANE_SWIFT_TRIPLE x86_64-unknown-none-elf)
# An interrupt lands on the current stack, so there is no red zone.
set(KANE_C_FLAGS -mno-red-zone -mgeneral-regs-only)
# Swift's own C shims use `long double`, which -mgeneral-regs-only refuses. x87 therefore
# stays reachable from Swift: a Double compiles silently, and 01-types.md forbids it.
set(KANE_SWIFT_C_FLAGS -mno-red-zone -mno-sse -mno-mmx)
# KERNBASE and 2 MiB, as stock. The loader puts this address at the start of the memory it chose.
set(KANE_KERNEL_BASE 0xffffffff80200000)
