# SPDX-License-Identifier: BSD-2-Clause
# Ordered maps over ranges of pages. docs/lld/address-spaces.md (The map) has the design.
kane_swift_module(maps-swift MODULE Maps LAYER 1
  SOURCES EntryMap.swift Gaps.swift Lists.swift Node.swift PageSpan.swift
  IMPORTS foundation-swift C_IMPORTS CFoundation)
