# SPDX-License-Identifier: BSD-2-Clause
# Vnodes, mounts, paths and open files. docs/lld/vnode-layer.md has the design.
kane_swift_module(vfs-swift MODULE Vfs LAYER 5
  SOURCES DescriptorTable.swift Directories.swift DirectoryEntries.swift File.swift FileStatus.swift
    FileSystem.swift FileSystemTable.swift Locked.swift Mount.swift Name.swift Refusal.swift RenameSet.swift Vnode.swift
  IMPORTS foundation-swift core-swift security-swift C_IMPORTS CFoundation)
