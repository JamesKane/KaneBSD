# SPDX-License-Identifier: BSD-2-Clause
# Signals as values. docs/lld/process-lifecycle.md (Signals, as far as M2 goes) has the design.
kane_swift_module(signals-swift MODULE Signals LAYER 1
  SOURCES AlternateStack.swift Decisions.swift FastBlock.swift Signal.swift SignalAction.swift SignalInfo.swift SignalSet.swift
  IMPORTS foundation-swift C_IMPORTS CFoundation)
