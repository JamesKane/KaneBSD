# SPDX-License-Identifier: BSD-2-Clause
# The parser of ELF executables and of `#!` lines, for `execve`.
# docs/lld/process-lifecycle.md (The ELF parser) has the design.
kane_swift_module(elf-swift MODULE Elf LAYER 1
  SOURCES Errors.swift Header.swift Image.swift Notes.swift Script.swift
  IMPORTS foundation-swift C_IMPORTS CFoundation)
