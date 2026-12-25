# SPDX-License-Identifier: BSD-2-Clause
kane_swift_module(arch-swift MODULE Arch LAYER 1 SOURCES AddressMap.swift ArmTimer.swift Arrival.swift BootSupport.swift CpuTable.swift
    CpuWords.swift DirectMap.swift EarlyConsole.swift Gic.swift Handoff.swift Hardware.swift IoApic.swift LoaderMetadata.swift
    LocalApic.swift PageFault.swift PageTable.swift PageTable+AMD64.swift PageTable+ARM64.swift PageTable+RISCV64.swift
    Plic.swift Protection.swift UserPageTable.swift Sbi.swift Tsc.swift Uart.swift
    PerCpu.swift Stack.swift StartCpu+AMD64.swift StartCpu+ARM64.swift StartCpu+RISCV64.swift
    Trap.swift Trap+AMD64.swift Trap+ARM64.swift Trap+RISCV64.swift
    UserFrame.swift UserRules.swift UserEntry.swift UserRegisters.swift ../contract/abi/generated/Constants-CLoader.swift
  INCLUDES "${CMAKE_CURRENT_SOURCE_DIR}/include" ${KANE_LOADER_INCLUDES}
  IMPORTS foundation-swift C_IMPORTS ArchC CFoundation CLoader
  DEPENDS "${KANE_FREEBSD_STAMP}")
add_dependencies(arch-swift abi-layout)

add_library(arch-layout OBJECT trapframe_check.c)
target_include_directories(arch-layout PRIVATE include)
target_include_directories(arch-layout SYSTEM PRIVATE ${KANE_FREEBSD_INCLUDES})
add_dependencies(arch-swift arch-layout)

# -fno-builtin: or the compiler sees memset in the loop of memset, and calls it.
add_library(arch-memory OBJECT memory.c stack_guard.c table_pool.c)
target_include_directories(arch-memory PRIVATE include)
target_compile_options(arch-memory PRIVATE -fno-builtin)
