# SPDX-License-Identifier: BSD-2-Clause
set(CMAKE_SYSTEM_PROCESSOR riscv64)
set(KANE_C_TRIPLE riscv64-unknown-none-elf)
# Swift ships its RV64 library under this name, not under -elf.
set(KANE_SWIFT_TRIPLE riscv64-none-none-eabi)
# RV64GC without F and D: the kernel never touches floating-point state.
set(KANE_C_FLAGS -march=rv64imac_zicsr_zifencei -mabi=lp64 -mcmodel=medany)
set(KANE_SWIFT_C_FLAGS ${KANE_C_FLAGS})
