# SPDX-License-Identifier: BSD-2-Clause
# `tmpfs`, and the root filesystem that is unpacked into one (docs/lld/vnode-layer.md,
# devfs and tmpfs; Mounts).
kane_swift_module(fs-tmpfs-swift MODULE TmpFs LAYER 5
  SOURCES Data.swift Directory.swift Mounting.swift Node.swift Options.swift Rename.swift Root.swift TmpFs.swift
  IMPORTS foundation-swift arch-swift core-swift security-swift vfs-swift maps-swift archive-swift C_IMPORTS CFoundation)
