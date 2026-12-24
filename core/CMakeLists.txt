# SPDX-License-Identifier: BSD-2-Clause
# Memory, threads and time. docs/lld/kernel-memory.md and docs/lld/threads.md have the design.
kane_swift_module(core-swift MODULE Core LAYER 3
  SOURCES exec/InterCpu.swift exec/Interrupts.swift exec/KernelWorld.swift exec/Pinned.swift exec/World.swift
    mem/Buddy.swift mem/Frames.swift mem/MemoryRuns.swift mem/MemoryWorld.swift
  IMPORTS foundation-swift arch-swift C_IMPORTS ArchC CFoundation)
