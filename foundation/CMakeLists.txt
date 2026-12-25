# SPDX-License-Identifier: BSD-2-Clause
# What everything is written against. docs/lld/foundation.md has the design.
# The name is not `Foundation`: on the build machine, where its tests run, Swift has one.
kane_swift_module(foundation-swift MODULE KernelFoundation LAYER 0
  SOURCES Address.swift BitFlags.swift Cell.swift Console.swift Context.swift Erased.swift Guarded.swift Late.swift LockRank.swift Method.swift Panic.swift Ref.swift
    SpinLock.swift Table.swift Text.swift User.swift
    generated/Errno.swift
  INCLUDES "${CMAKE_CURRENT_SOURCE_DIR}/include"
  C_IMPORTS CFoundation
  # For Cell.swift only. No other module gets it.
  FEATURES RawLayout)
