# SPDX-License-Identifier: BSD-2-Clause
# The cross toolchain: the pinned Swift, and the clang and lld it ships.
# docs/design/01-types.md says why each Swift flag is here.

set(KANE_ISA "" CACHE STRING "amd64, arm64 or riscv64")
set(KANE_TOOLCHAIN "" CACHE PATH "Swift toolchain root, the directory that holds usr/bin")
# try_compile reads this file again, in a project that has none of our cache.
list(APPEND CMAKE_TRY_COMPILE_PLATFORM_VARIABLES KANE_ISA KANE_TOOLCHAIN)

if(NOT KANE_ISA MATCHES "^(amd64|arm64|riscv64)$")
  message(FATAL_ERROR "KANE_ISA is '${KANE_ISA}'. Configure with a preset: cmake --preset amd64")
endif()

file(STRINGS "${CMAKE_CURRENT_LIST_DIR}/../.swift-version" KANE_SWIFT_VERSION LIMIT_COUNT 1)
if(NOT KANE_TOOLCHAIN)
  execute_process(
    COMMAND swiftly use --print-location
    WORKING_DIRECTORY "${CMAKE_CURRENT_LIST_DIR}/.."
    OUTPUT_VARIABLE _location OUTPUT_STRIP_TRAILING_WHITESPACE
    ERROR_VARIABLE _error RESULT_VARIABLE _result)
  if(NOT _result EQUAL 0 OR NOT EXISTS "${_location}/usr/bin/swiftc")
    message(FATAL_ERROR "Swift ${KANE_SWIFT_VERSION} was not found. "
      "Run `swiftly install ${KANE_SWIFT_VERSION}`, or set KANE_TOOLCHAIN.\n${_error}")
  endif()
  set(KANE_TOOLCHAIN "${_location}" CACHE PATH "" FORCE)
endif()

# A different compiler invalidates what the probes proved, so it is refused.
execute_process(COMMAND "${KANE_TOOLCHAIN}/usr/bin/swiftc" --version
  OUTPUT_VARIABLE _version ERROR_QUIET)
string(REPLACE "." "\\." _pinned "${KANE_SWIFT_VERSION}")
if(NOT _version MATCHES "swift-${_pinned}-RELEASE")
  message(FATAL_ERROR "${KANE_TOOLCHAIN} is not Swift ${KANE_SWIFT_VERSION}, which .swift-version pins:\n${_version}")
endif()

set(CMAKE_SYSTEM_NAME Generic)
include("${CMAKE_CURRENT_LIST_DIR}/isa/${KANE_ISA}.cmake")

set(_bin "${KANE_TOOLCHAIN}/usr/bin")
set(CMAKE_C_COMPILER "${_bin}/clang")
set(CMAKE_ASM_COMPILER "${_bin}/clang")
set(CMAKE_Swift_COMPILER "${_bin}/swiftc")
set(CMAKE_LINKER "${_bin}/ld.lld")
set(CMAKE_AR "${_bin}/llvm-ar")
set(CMAKE_RANLIB "${_bin}/llvm-ranlib")
set(CMAKE_C_COMPILER_TARGET "${KANE_C_TRIPLE}")
set(CMAKE_ASM_COMPILER_TARGET "${KANE_C_TRIPLE}")
set(CMAKE_Swift_COMPILER_TARGET "${KANE_SWIFT_TRIPLE}")
set(CMAKE_TRY_COMPILE_TARGET_TYPE STATIC_LIBRARY)

# Position-independent code links into either ELF form, so the loader experiment
# (M0, step 2) can choose the form without changing how anything is compiled.
# -nostdlibinc: a bare-metal target still searches /usr/include, and finds this machine's.
# -fdirect-access-external-data: or the code reads the address of the stack guard from the
# GOT. That holds the linked address, and arm64 and riscv64 start at another one.
set(_common -nostdlibinc -fPIE -fvisibility=hidden -ffunction-sections -fdata-sections -fno-omit-frame-pointer
  -fdirect-access-external-data)

list(JOIN _common " " _common_text)
list(JOIN KANE_C_FLAGS " " _isa_text)
# Plain variables, not the usual _INIT ones. Those are copied into the cache once, and
# a later edit of this file would then change nothing in a tree that exists already.
set(CMAKE_C_FLAGS "-std=c23 -ffreestanding -Wall -Wextra -Werror -fstack-protector-strong ${_isa_text} ${_common_text}")
set(CMAKE_ASM_FLAGS "${_isa_text} ${_common_text}")

set(_swift
  -enable-experimental-feature Embedded
  -enable-experimental-feature Lifetimes
  -strict-memory-safety
  -Werror StrictMemorySafety
  -Werror EmbeddedRestrictions
  -parse-as-library
  # The run-time exclusivity check needs a runtime that a kernel does not have.
  -enforce-exclusivity=unchecked
  -Xfrontend -function-sections
  # The checks that cost time: the order of locks, and freed memory that is still used.
  -D KANE_DEBUG
  # Not -ffreestanding: with it, LLVM inlines no C function into Swift, and every
  # accessor for a device register becomes a call (tests/probes/InlineC.swift).
  -Xcc -std=c23)
foreach(_flag IN LISTS KANE_SWIFT_C_FLAGS _common)
  list(APPEND _swift -Xcc ${_flag})
endforeach()
list(JOIN _swift " " CMAKE_Swift_FLAGS)
set(CMAKE_Swift_FLAGS_RELWITHDEBINFO "-Osize -g")
set(CMAKE_Swift_COMPILATION_MODE wholemodule)

# The kernel is linked by lld itself, with our script and no driver in between.
set(CMAKE_C_LINK_EXECUTABLE "<CMAKE_LINKER> <LINK_FLAGS> <OBJECTS> -o <TARGET> <LINK_LIBRARIES>")
