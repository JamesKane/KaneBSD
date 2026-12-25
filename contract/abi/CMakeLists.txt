# SPDX-License-Identifier: BSD-2-Clause
# FreeBSD's contract, from FreeBSD's own headers. docs/lld/abi-import.md has the design.
# `./kb abi` writes freebsd/, generated/ and the umbrella headers.

# <machine/...> and <x86/...> have no fixed place in FreeBSD's tree.
set(_freebsd "${CMAKE_CURRENT_SOURCE_DIR}/freebsd")
set(_links "${PROJECT_BINARY_DIR}/abi")
set(_machine ${KANE_ISA})
if(KANE_ISA STREQUAL riscv64)
  set(_machine riscv)
endif()
file(MAKE_DIRECTORY "${_links}")
file(CREATE_LINK "${_freebsd}/sys/${_machine}/include" "${_links}/machine" SYMBOLIC)
file(CREATE_LINK "${_freebsd}/sys/x86/include" "${_links}/x86" SYMBOLIC)
set(KANE_FREEBSD_INCLUDES "${_links}" "${_freebsd}/sys" "${_freebsd}/include")
set(KANE_FREEBSD_INCLUDES "${KANE_FREEBSD_INCLUDES}" PARENT_SCOPE)
set(KANE_LOADER_INCLUDES "${CMAKE_CURRENT_SOURCE_DIR}/include/CLoader" ${KANE_FREEBSD_INCLUDES} PARENT_SCOPE)
# Changes with every import, and stands for all the headers.
set(KANE_FREEBSD_STAMP "${PROJECT_SOURCE_DIR}/IMPORTS.tsv")
set(KANE_FREEBSD_STAMP "${KANE_FREEBSD_STAMP}" PARENT_SCOPE)

# Every size and offset, computed for FreeBSD's target and checked for ours.
add_library(abi-layout OBJECT generated/layout-CFreeBSD.c generated/layout-CLoader.c generated/layout-CNetlink.c)
target_include_directories(abi-layout PRIVATE include)
target_include_directories(abi-layout SYSTEM PRIVATE ${KANE_FREEBSD_INCLUDES})
add_test(NAME abi-layout.refuses-another-layout
  COMMAND ${CMAKE_C_COMPILER} -target ${KANE_C_TRIPLE} -std=c23 -nostdlibinc -w -fsyntax-only -fpack-struct=1
    -I include "-I$<JOIN:${KANE_FREEBSD_INCLUDES},;-I>" generated/layout-CFreeBSD.c
  WORKING_DIRECTORY "${CMAKE_CURRENT_SOURCE_DIR}" COMMAND_EXPAND_LISTS)
set_tests_properties(abi-layout.refuses-another-layout PROPERTIES PASS_REGULAR_EXPRESSION "static assertion failed")

kane_swift_module(abi-swift MODULE ABI LAYER 6 IMPORTS foundation-swift C_IMPORTS CFreeBSD CNetlink
  SOURCES Ioctl.swift Record.swift SyscallWords.swift generated/Constants-CFreeBSD.swift generated/Ioctls.swift generated/Syscalls.swift
  INCLUDES "${CMAKE_CURRENT_SOURCE_DIR}/include/CFreeBSD" "${CMAKE_CURRENT_SOURCE_DIR}/include/CNetlink"
    ${KANE_FREEBSD_INCLUDES}
  DEPENDS "${KANE_FREEBSD_STAMP}")
add_dependencies(abi-swift abi-layout)
