# SPDX-License-Identifier: BSD-2-Clause
# The machine graph. docs/lld/machine-graph.md has the design.
kane_swift_module(machine-swift MODULE Machine LAYER 2
  SOURCES Acpi.swift Corrections.swift Description.swift DeviceTree.swift Graph.swift Resolve.swift Start.swift
  IMPORTS foundation-swift C_IMPORTS CFoundation)
