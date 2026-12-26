# SPDX-License-Identifier: BSD-2-Clause
# What a program of FreeBSD's finds. docs/lld/process-lifecycle.md (Delivery) has the signals.
kane_swift_module(signal-frame-swift MODULE SignalFrame LAYER 6
  SOURCES SignalFrame.swift FrameAMD64.swift FrameARM64.swift FrameRISCV64.swift Faults.swift ProgramSignals.swift
    ProgramStack.swift ProgramImage.swift
    generated/SignalLayouts.swift
  IMPORTS foundation-swift arch-swift core-swift signals-swift process-swift C_IMPORTS CFoundation ArchC)
