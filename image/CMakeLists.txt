# SPDX-License-Identifier: BSD-2-Clause
set(_arch "${PROJECT_SOURCE_DIR}/arch")
kane_swift_module(kernel-swift MODULE Kernel SOURCES Main.swift INCLUDES "${_arch}/include")

add_executable(kernel "${_arch}/${KANE_ISA}/entry.S")
target_link_libraries(kernel PRIVATE kernel-swift)
set(_script "${CMAKE_CURRENT_SOURCE_DIR}/kernel.ld")
# --orphan-handling: every section is placed on purpose, or the link fails.
target_link_options(kernel PRIVATE -nostdlib -static --gc-sections --orphan-handling=error
  -z max-page-size=0x1000 -T "${_script}")
set_target_properties(kernel PROPERTIES LINKER_LANGUAGE C LINK_DEPENDS "${_script}")
