# SPDX-License-Identifier: BSD-2-Clause
kane_swift_module(arch-swift MODULE Arch LAYER 1 SOURCES AddressMap.swift CpuTable.swift EarlyConsole.swift Handoff.swift
    Hardware.swift LoaderMetadata.swift PageTable.swift PerCpu.swift Stack.swift Trap.swift
    ../contract/abi/generated/Constants-CLoader.swift
  INCLUDES "${CMAKE_CURRENT_SOURCE_DIR}/include" ${KANE_LOADER_INCLUDES}
  IMPORTS foundation-swift C_IMPORTS ArchC CFoundation CLoader
  DEPENDS "${KANE_FREEBSD_STAMP}")
add_dependencies(arch-swift abi-layout)

add_library(arch-layout OBJECT trapframe_check.c)
target_include_directories(arch-layout PRIVATE include)
target_include_directories(arch-layout SYSTEM PRIVATE ${KANE_FREEBSD_INCLUDES})
add_dependencies(arch-swift arch-layout)

# -fno-builtin: or the compiler sees memset in the loop of memset, and calls it.
add_library(arch-memory OBJECT memory.c stack_guard.c)
target_compile_options(arch-memory PRIVATE -fno-builtin)
