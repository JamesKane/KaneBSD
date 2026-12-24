# SPDX-License-Identifier: BSD-2-Clause
kane_swift_module(arch-swift MODULE Arch LAYER 1 SOURCES EarlyConsole.swift Handoff.swift LoaderMetadata.swift
    Stack.swift
    ../contract/abi/generated/Constants-CLoader.swift
  INCLUDES "${CMAKE_CURRENT_SOURCE_DIR}/include" ${KANE_LOADER_INCLUDES}
  IMPORTS foundation-swift C_IMPORTS ArchC CFoundation CLoader
  DEPENDS "${KANE_FREEBSD_STAMP}")
add_dependencies(arch-swift abi-layout)

# -fno-builtin: or the compiler sees memset in the loop of memset, and calls it.
add_library(arch-memory OBJECT memory.c stack_guard.c)
target_compile_options(arch-memory PRIVATE -fno-builtin)
