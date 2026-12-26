# SPDX-License-Identifier: BSD-2-Clause
# Vnodes, mounts, paths and open files. docs/lld/vnode-layer.md has the design.
kane_swift_module(vfs-swift MODULE Vfs LAYER 5
  SOURCES DescriptorTable.swift Buffers.swift DescriptorSlots.swift Pipe.swift PipeRing.swift PipeSteps.swift Ranges.swift ReadWrite.swift VnodeFile.swift Directories.swift DirectoryEntries.swift File.swift FileStatus.swift Execution.swift
    FileSystem.swift FileSystemTable.swift Gates.swift Life.swift Locked.swift Mount.swift MountTable.swift Name.swift Options.swift
    Refusal.swift RenameSet.swift Vnode.swift VnodeEnder.swift VnodeNames.swift
    Attributes.swift CopyRange.swift FileLocks.swift Listing.swift Queries.swift Changes.swift Path.swift Rename.swift Tree.swift TreeRename.swift VnodeTree.swift Walk.swift
  IMPORTS foundation-swift core-swift security-swift C_IMPORTS CFoundation)
