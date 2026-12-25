# SPDX-License-Identifier: BSD-2-Clause
cmake_minimum_required(VERSION 3.29)
if(NOT CMAKE_TOOLCHAIN_FILE)
  message(FATAL_ERROR "Configure with a preset (cmake --preset amd64), or use ./kb build")
endif()
project(kanebsd LANGUAGES C ASM Swift)
set(CMAKE_EXPORT_COMPILE_COMMANDS ON)
list(APPEND CMAKE_MODULE_PATH "${CMAKE_CURRENT_SOURCE_DIR}/cmake")
include(KaneModule)

# The probe runner compiles with exactly these flags, less the optimisation level.
file(CONFIGURE OUTPUT "${CMAKE_BINARY_DIR}/swift-command.txt"
  CONTENT "@CMAKE_Swift_COMPILER@ -target @KANE_SWIFT_TRIPLE@ @CMAKE_Swift_FLAGS@\n" @ONLY)

enable_testing()
add_subdirectory(foundation)
add_subdirectory(contract/abi)
add_subdirectory(arch)
add_subdirectory(machine)
add_subdirectory(lib/maps)
add_subdirectory(lib/archive)
add_subdirectory(lib/signals)
add_subdirectory(core)
add_subdirectory(services/security)
add_subdirectory(services/vfs)
add_subdirectory(services/fs-tmpfs)
add_subdirectory(image)
add_subdirectory(tests/checks)
kane_write_modules()
