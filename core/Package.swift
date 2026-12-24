// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
// For the tests and models on the build machine, of the files here that need no CPU of their
// own. The kernel's build is CMakeLists.txt.
import PackageDescription

let package = Package(
    name: "core",
    products: [.library(name: "Core", targets: ["Core"])],
    dependencies: [.package(path: "../foundation"), .package(path: "../arch")],
    targets: [
        .target(name: "Core", dependencies: [
            .product(name: "KernelFoundation", package: "foundation"), .product(name: "Arch", package: "arch"),
        ], path: ".", sources: ["exec/Exec.swift", "exec/InterCpu.swift", "exec/RunQueue.swift", "exec/ThreadCore.swift", "exec/TimerHeap.swift", "exec/World.swift", "mem/BootMemory.swift", "mem/Buddy.swift", "mem/Frames.swift",
            "mem/Magazines.swift", "mem/MemoryRuns.swift", "mem/MemoryWorld.swift", "mem/PageTableWalker.swift", "mem/ShootDown.swift",
            "mem/Zone.swift"],
                // As for `Check`: a model's thread can stop anywhere in this code.
                swiftSettings: [.strictMemorySafety(), .unsafeFlags(["-enable-testing", "-enforce-exclusivity=unchecked"])]),
        .testTarget(name: "CoreTests", dependencies: ["Core"], path: "Tests/CoreTests"),
    ],
    swiftLanguageModes: [.v5]
)
