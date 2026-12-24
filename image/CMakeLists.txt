# SPDX-License-Identifier: BSD-2-Clause
kane_swift_module(kernel-swift MODULE Kernel LAYER 7 SOURCES ArchTest+AMD64.swift ArchTest+ARM64.swift ArchTest+RISCV64.swift
    ConsoleTest.swift EarlyMemory.swift FoundationTest.swift KernelSpaceTest.swift Main.swift
    PaddingTest.swift PanicTest.swift Services.swift TemporaryFrames.swift TemporaryRuns.swift
  IMPORTS foundation-swift arch-swift core-swift abi-swift C_IMPORTS ArchC CFoundation CFreeBSD)

# FreeBSD's loader refuses a kernel that has no dynamic section, and lld writes one into
# a fixed-address image only when a shared library is linked. So there is an empty one,
# as stock has (hack.pic). --as-needed keeps its name out of the kernel.
set(_empty "${CMAKE_CURRENT_BINARY_DIR}/empty.so")
file(CONFIGURE OUTPUT empty.S CONTENT "")
add_custom_command(OUTPUT "${_empty}"
  COMMAND ${CMAKE_ASM_COMPILER} -target ${KANE_C_TRIPLE} ${KANE_C_FLAGS} -c empty.S -o empty.o
  COMMAND ${CMAKE_LINKER} -shared empty.o -o "${_empty}"
  DEPENDS empty.S WORKING_DIRECTORY "${CMAKE_CURRENT_BINARY_DIR}" VERBATIM)
add_custom_target(empty-library DEPENDS "${_empty}")

# Not a library: the linker would leave out a file that nothing names.
file(GLOB _assembly CONFIGURE_DEPENDS "${PROJECT_SOURCE_DIR}/arch/${KANE_ISA}/*.S")
add_executable(kernel ${_assembly})
target_include_directories(kernel PRIVATE "${PROJECT_SOURCE_DIR}/arch/include")
target_link_libraries(kernel PRIVATE kernel-swift core-swift foundation-swift arch-swift abi-swift arch-memory --as-needed "${_empty}")
set(_script "${CMAKE_CURRENT_SOURCE_DIR}/kernel.ld")
# --hash-style=sysv: the loader looks symbols up in the old hash table only.
# --orphan-handling: every section is placed on purpose, or the link fails.
# --discard-locals: riscv64's local labels would else be what a backtrace's addresses are named.
target_link_options(kernel PRIVATE --gc-sections --orphan-handling=error --discard-locals -z max-page-size=0x1000
  --hash-style=sysv --export-dynamic-symbol=kernphys --defsym=kernel_base=${KANE_KERNEL_BASE}
  -T "${_script}")
set_target_properties(kernel PROPERTIES LINKER_LANGUAGE C LINK_DEPENDS "${_script};${_empty}")
add_dependencies(kernel empty-library)
add_custom_command(TARGET kernel POST_BUILD
  COMMAND ${CMAKE_COMMAND} "-DNM=${KANE_TOOLCHAIN}/usr/bin/llvm-nm" "-DKERNEL=$<TARGET_FILE:kernel>"
    -P "${PROJECT_SOURCE_DIR}/cmake/CheckLinked.cmake" VERBATIM)
set_property(TARGET kernel APPEND PROPERTY LINK_DEPENDS "${PROJECT_SOURCE_DIR}/cmake/CheckLinked.cmake")
