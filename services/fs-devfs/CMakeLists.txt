# SPDX-License-Identifier: BSD-2-Clause
# `devfs`: the nodes of the devices, and the few devices that have no driver of their own
# (docs/lld/vnode-layer.md, devfs and tmpfs).
kane_swift_module(fs-devfs-swift MODULE DevFs LAYER 5
  SOURCES Devfs.swift Devices.swift Nodes.swift
  IMPORTS foundation-swift arch-swift core-swift security-swift vfs-swift maps-swift C_IMPORTS CFoundation)
