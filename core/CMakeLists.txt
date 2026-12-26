# SPDX-License-Identifier: BSD-2-Clause
# Memory, threads and time. docs/lld/kernel-memory.md and docs/lld/threads.md have the design.
kane_swift_module(core-swift MODULE Core LAYER 3
  SOURCES Debugger.swift Dump.swift exec/Attention.swift exec/Clock.swift exec/ConsoleInput.swift exec/Exec.swift exec/Exit.swift exec/Body.swift exec/GroupLock.swift exec/Held.swift exec/InterCpu.swift
    exec/Interrupts.swift exec/KernelWorld.swift exec/Lending.swift exec/Pinned.swift exec/Platform.swift exec/Program.swift exec/RunQueue.swift
    exec/SharedLock.swift exec/SleepLock.swift exec/StartCpus.swift exec/Stop.swift exec/Switch.swift exec/ThreadCore.swift exec/Thread.swift exec/ThreadOwned.swift exec/UserMode.swift
    exec/Timer.swift exec/TimerHeap.swift exec/Use.swift exec/WaitEnd.swift exec/WaitList.swift exec/World.swift
    mem/Allocate.swift mem/BootMemory.swift mem/Buddy.swift mem/DataMover.swift mem/Frames.swift mem/KernelSpace.swift
    mem/Magazines.swift mem/MemoryRuns.swift mem/MemoryWorld.swift mem/Fault.swift mem/MapEntry.swift mem/ProgramMap.swift mem/ProgramSpace.swift mem/ForkSpace.swift mem/Hold.swift mem/AddressSpace.swift mem/MemoryObject.swift mem/Objects.swift mem/Collapse.swift
    mem/KernelObjects.swift mem/PageIndex.swift mem/PageSlot.swift mem/PageTableWalker.swift mem/ShootDown.swift mem/UserRoot.swift mem/ProgramTables.swift mem/SpaceRoot.swift mem/MappingLists.swift mem/KernelSpaceRoot.swift
    mem/UserMemory.swift
    mem/Zone.swift
  IMPORTS foundation-swift arch-swift machine-swift maps-swift C_IMPORTS ArchC CFoundation)
