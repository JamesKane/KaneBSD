// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
// For the tests and models on the build machine, of the files here that need no CPU of their
// own. The kernel's build is CMakeLists.txt.
import PackageDescription

let package = Package(
    name: "core",
    products: [.library(name: "Core", targets: ["Core"])],
    // KBCore has the dump's reader, which the tests give what the kernel's writer wrote.
    dependencies: [.package(path: "../foundation"), .package(path: "../arch"), .package(path: "../lib/maps"), .package(path: "../tools")],
    targets: [
        .target(name: "Core", dependencies: [
            .product(name: "KernelFoundation", package: "foundation"), .product(name: "Arch", package: "arch"),
            .product(name: "Maps", package: "maps"),
        ], path: ".", sources: ["Debugger.swift", "Dump.swift", "exec/Attention.swift", "exec/Clock.swift", "exec/ConsoleInput.swift", "exec/Exec.swift", "exec/Held.swift", "exec/InterCpu.swift", "exec/Lending.swift",
            "exec/Pinned.swift", "exec/RunQueue.swift", "exec/SharedLock.swift", "exec/SleepLock.swift", "exec/ThreadOwned.swift", "exec/Use.swift", "exec/Switch.swift", "exec/ThreadCore.swift",
            "exec/Timer.swift", "exec/TimerHeap.swift", "exec/WaitEnd.swift", "exec/WaitList.swift", "exec/World.swift", "mem/BootMemory.swift", "mem/Buddy.swift", "mem/Frames.swift",
            "mem/Magazines.swift", "mem/MemoryRuns.swift", "mem/MemoryWorld.swift", "mem/Fault.swift", "mem/MapEntry.swift", "mem/ProgramMap.swift", "mem/ProgramSpace.swift", "mem/ForkSpace.swift", "mem/Hold.swift", "mem/MemoryObject.swift", "mem/Objects.swift", "mem/Collapse.swift", "mem/PageIndex.swift", "mem/PageSlot.swift", "mem/PageTableWalker.swift", "mem/ShootDown.swift", "mem/UserRoot.swift", "mem/ProgramTables.swift", "mem/SpaceRoot.swift", "mem/MappingLists.swift",
            "mem/Zone.swift"],
                // As for `Check`: a model's thread can stop anywhere in this code.
                swiftSettings: [.strictMemorySafety(), .unsafeFlags(["-enable-testing", "-enforce-exclusivity=unchecked"])]),
        .testTarget(name: "CoreTests", dependencies: ["Core", .product(name: "KBCore", package: "tools")], path: "Tests/CoreTests"),
    ],
    swiftLanguageModes: [.v5]
)
