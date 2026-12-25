# SPDX-License-Identifier: BSD-2-Clause
# The reader of `ustar` archives, from which the root filesystem is unpacked
# (docs/lld/vnode-layer.md, Mounts).
kane_swift_module(archive-swift MODULE Archive LAYER 1
  SOURCES Tar.swift
  IMPORTS foundation-swift C_IMPORTS CFoundation)
