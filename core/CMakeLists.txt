# SPDX-License-Identifier: BSD-2-Clause
# Memory, threads and time. docs/lld/kernel-memory.md and docs/lld/threads.md have the design.
kane_swift_module(core-swift MODULE Core LAYER 3
  SOURCES exec/InterCpu.swift exec/Interrupts.swift exec/KernelWorld.swift exec/Pinned.swift
    exec/Platform.swift exec/World.swift
    mem/Allocate.swift mem/BootMemory.swift mem/Buddy.swift mem/Frames.swift mem/KernelSpace.swift
    mem/Magazines.swift mem/MemoryRuns.swift mem/MemoryWorld.swift mem/PageTableWalker.swift mem/ShootDown.swift
    mem/Zone.swift
  IMPORTS foundation-swift arch-swift machine-swift C_IMPORTS ArchC CFoundation)
