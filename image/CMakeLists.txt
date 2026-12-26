# SPDX-License-Identifier: BSD-2-Clause
# The graph of the machine that ./kb starts, from tests/corpus/, for PlatformTest.swift.
set(_corpus "${PROJECT_SOURCE_DIR}/tests/corpus")
set(_expected "${CMAKE_CURRENT_BINARY_DIR}/ExpectedGraph.swift")
if(KANE_ISA STREQUAL "amd64")
  set(_graphs amd64-q35-acpi amd64-q35-acpi)
elseif(KANE_ISA STREQUAL "arm64")
  set(_graphs arm64-virt-acpi arm64-virt-el2-acpi)
else()
  set(_graphs riscv64-virt-dt riscv64-virt-dt)
endif()
list(GET _graphs 0 _graph)
list(GET _graphs 1 _graph_el2)
file(READ "${_corpus}/${_graph}.graph" _text)
file(READ "${_corpus}/${_graph_el2}.graph" _text_el2)
if(KANE_ISA STREQUAL "riscv64")
  # The corpus is of QEMU's own tree. The kernel sees what OpenSBI has made of it: the flash is
  # off limits, and the PLIC's contexts for M-mode are gone.
  string(REPLACE "flash@20000000\n" "flash@20000000 [disabled]\n" _text "${_text}")
  foreach(_intc 5 7 9 11)
    string(REPLACE "-> #${_intc} line 11 as-is <0xb>" "-> #${_intc} no line as-is <0xffffffff>" _text "${_text}")
  endforeach()
  set(_text_el2 "${_text}")
endif()
file(CONFIGURE OUTPUT "${_expected}" @ONLY CONTENT "// SPDX-License-Identifier: BSD-2-Clause
// Made from tests/corpus/ by image/CMakeLists.txt.
let expectedGraph: StaticString = #\"\"\"
@_text@\"\"\"#
let expectedGraphAtEL2: StaticString = #\"\"\"
@_text_el2@\"\"\"#
")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${_corpus}/${_graph}.graph" "${_corpus}/${_graph_el2}.graph")

# Sources are given from this directory.
file(RELATIVE_PATH _expected_source "${CMAKE_CURRENT_SOURCE_DIR}" "${_expected}")

kane_swift_module(kernel-swift MODULE Kernel LAYER 7 SOURCES "${_expected_source}" ArchTest+AMD64.swift ArchTest+ARM64.swift ArchTest+RISCV64.swift
    ConsoleTest.swift CpuTest.swift FaultTest.swift FileTest.swift FoundationTest.swift KernelSpaceTest.swift Main.swift MemoryTest.swift
    LockTest.swift MapTest.swift ObjectTest.swift PaddingTest.swift PanicTest.swift PlatformTest.swift ProgramTest.swift SecurityTest.swift Services.swift SmpMemoryTest.swift ThreadTest.swift TimerTest.swift UseTest.swift
    UserTableTest.swift SpaceTest.swift UserModeTest.swift CallTest.swift VnodeTest.swift TreeFs.swift WalkTest.swift
    OpenFileTest.swift ProcessTest.swift Root.swift TmpFsTest.swift
    SignalTest.swift
    TreeTest.swift
    ProcessFixture.swift ThreadsTest.swift
    ForkTest.swift
    Devices.swift DevicesTest.swift
    SignalDeliveryTest.swift
    FreeBSDPrograms.swift ExecveTest.swift
  INCLUDES "${CMAKE_CURRENT_SOURCE_DIR}/include"
  IMPORTS foundation-swift arch-swift machine-swift core-swift security-swift vfs-swift fs-tmpfs-swift process-swift signals-swift archive-swift maps-swift abi-swift fs-devfs-swift terminal-swift system-calls-swift elf-swift signal-frame-swift C_IMPORTS ArchC CFoundation CFreeBSD KernelLinked)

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
target_link_libraries(kernel PRIVATE kernel-swift vfs-swift security-swift maps-swift core-swift machine-swift foundation-swift arch-swift abi-swift arch-memory --as-needed "${_empty}")
target_link_libraries(kernel PRIVATE fs-tmpfs-swift archive-swift process-swift signals-swift)
target_link_libraries(kernel PRIVATE terminal-swift fs-devfs-swift)
target_link_libraries(kernel PRIVATE system-calls-swift elf-swift)
target_link_libraries(kernel PRIVATE signal-frame-swift)
set(_script "${CMAKE_CURRENT_SOURCE_DIR}/kernel.ld")
# --hash-style=sysv: the loader looks symbols up in the old hash table only.
# --orphan-handling: every section is placed on purpose, or the link fails.
# --discard-locals: riscv64's local labels would else be what a backtrace's addresses are named.
target_link_options(kernel PRIVATE --gc-sections --orphan-handling=error --discard-locals -z max-page-size=0x1000
  --hash-style=sysv --build-id=sha1 --export-dynamic-symbol=kernphys --defsym=kernel_base=${KANE_KERNEL_BASE}
  -T "${_script}")
set_target_properties(kernel PROPERTIES LINKER_LANGUAGE C LINK_DEPENDS "${_script};${_empty}")
add_dependencies(kernel empty-library)
add_custom_command(TARGET kernel POST_BUILD
  COMMAND ${CMAKE_COMMAND} "-DNM=${KANE_TOOLCHAIN}/usr/bin/llvm-nm" "-DKERNEL=$<TARGET_FILE:kernel>"
    -P "${PROJECT_SOURCE_DIR}/cmake/CheckLinked.cmake" VERBATIM)
set_property(TARGET kernel APPEND PROPERTY LINK_DEPENDS "${PROJECT_SOURCE_DIR}/cmake/CheckLinked.cmake")

# The call tests' program (tests/calls/README), for FreeBSD as it would be built there, and
# what stock made it write. Both are in the kernel, for CallTest.swift.
set(_calls "${PROJECT_SOURCE_DIR}/tests/calls")
set(_calls_triple x86_64-unknown-freebsd15.0)
if(KANE_ISA STREQUAL "arm64")
  set(_calls_triple aarch64-unknown-freebsd15.0)
elseif(KANE_ISA STREQUAL "riscv64")
  set(_calls_triple riscv64-unknown-freebsd15.0)
endif()
set(_calls_sources ${_calls}/calls.c ${_calls}/identity.c ${_calls}/files.c ${_calls}/missing.c
  ${_calls}/capability.c ${_calls}/endings.c ${_calls}/modes.c
  ${_calls}/paths.c ${_calls}/status.c ${_calls}/handles.c ${_calls}/execve.c
  ${_calls}/processes.c ${_calls}/credentials.c ${_calls}/signals.c ${_calls}/threads.c ${_calls}/memory.c
  ${_calls}/stress.c)
add_custom_command(OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/calls.elf"
  COMMAND ${CMAKE_C_COMPILER} -target ${_calls_triple} -std=c17 -ffreestanding -nostdlib -nostdlibinc -static
    -fuse-ld=lld -O1 -Wall -Wextra -Werror -fno-stack-protector
    -Wl,--image-base=0x400000,--build-id=none -I "${PROJECT_SOURCE_DIR}/contract/abi/freebsd/sys"
    -I "${PROJECT_BINARY_DIR}/abi" -I "${PROJECT_SOURCE_DIR}/contract/abi/freebsd/include"
    ${_calls_sources} -o "${CMAKE_CURRENT_BINARY_DIR}/calls.elf"
  DEPENDS ${_calls_sources} ${_calls}/calls.h ${_calls}/fs.h VERBATIM)
add_custom_target(calls-program DEPENDS "${CMAKE_CURRENT_BINARY_DIR}/calls.elf")
target_sources(kernel PRIVATE "${_calls}/embed.S")
set_source_files_properties("${_calls}/embed.S" PROPERTIES
  COMPILE_OPTIONS "-I;${CMAKE_CURRENT_BINARY_DIR};-DCALLS_TRANSCRIPT=\"${_calls}/transcript-${KANE_ISA}.txt\""
  OBJECT_DEPENDS "${CMAKE_CURRENT_BINARY_DIR}/calls.elf;${_calls}/transcript-${KANE_ISA}.txt")
add_dependencies(kernel calls-program)

# The probe of a new program's start (tests/execve/README), built as the call tests' program.
set(_probe "${PROJECT_SOURCE_DIR}/tests/execve")
add_custom_command(OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/probe.elf"
  COMMAND ${CMAKE_C_COMPILER} -target ${_calls_triple} -std=c17 -ffreestanding -nostdlib -nostdlibinc -static
    -fuse-ld=lld -O1 -fno-omit-frame-pointer -isystem "${PROJECT_SOURCE_DIR}/contract/abi/freebsd/sys"
    "${_probe}/probe.c" -o "${CMAKE_CURRENT_BINARY_DIR}/probe.elf"
  DEPENDS "${_probe}/probe.c" VERBATIM)
add_custom_target(probe-program DEPENDS "${CMAKE_CURRENT_BINARY_DIR}/probe.elf")
target_sources(kernel PRIVATE "${_probe}/embed.S")
set_source_files_properties("${_probe}/embed.S" PROPERTIES
  COMPILE_OPTIONS "-I;${CMAKE_CURRENT_BINARY_DIR};-DPROBE_TRANSCRIPT=\"${_probe}/transcript-${KANE_ISA}.txt\""
  OBJECT_DEPENDS "${CMAKE_CURRENT_BINARY_DIR}/probe.elf;${_probe}/transcript-${KANE_ISA}.txt")
add_dependencies(kernel probe-program)
