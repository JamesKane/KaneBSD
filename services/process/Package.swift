// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
// For the models and tests on the build machine, of the files here that are written against what the
// locks guard. The kernel's build is CMakeLists.txt.
import PackageDescription

let package = Package(
    name: "process",
    products: [.library(name: "Processes", targets: ["Processes"])],
    dependencies: [.package(path: "../../foundation"), .package(path: "../../core"), .package(path: "../../lib/signals")],
    targets: [
        .target(name: "Processes", dependencies: [
            .product(name: "KernelFoundation", package: "foundation"), .product(name: "Core", package: "core"),
            .product(name: "Signals", package: "signals"),
        ], path: ".", exclude: [
            "CMakeLists.txt", "Tests", "PendingSignals.swift", "Posting.swift", "Process.swift", "ProcessState.swift",
            "ProcessTree.swift", "ProgramThread.swift", "SignalRecord.swift", "SignalState.swift", "Groups.swift",
            "Wait.swift", "Terminals.swift", "Contract.swift", "Caller.swift", "CallServices.swift", "Fork.swift",
            "Exit.swift", "Places.swift", "Deliver.swift", "Random.swift", "ExecveArguments.swift", "ExecveLoad.swift",
            "Execve.swift", "StartProgram.swift",
            "CallSignals.swift", "CallThreads.swift", "Umtx.swift", "CallIdentity.swift", "CallReapers.swift",
        ], sources: [
            "SignalSteps.swift", "Gather.swift", "Stop.swift", "LookAtAttention.swift", "ReturnToUser.swift",
            "TreeValues.swift", "ProcessId.swift", "TreeSteps.swift", "GroupSteps.swift", "WaitSteps.swift",
            "ForkSteps.swift", "ExitSteps.swift", "ExecveSteps.swift",
        ],
                // As for `Core`: a model's thread can stop anywhere in this code.
                swiftSettings: [
                    .enableExperimentalFeature("Lifetimes"), .strictMemorySafety(),
                    .unsafeFlags(["-O", "-enable-testing", "-enforce-exclusivity=unchecked"]),
                ]),
        .testTarget(name: "ProcessTests", dependencies: [
            "Processes", .product(name: "KernelFoundation", package: "foundation"),
            .product(name: "Core", package: "core"), .product(name: "Signals", package: "signals"),
        ], path: "Tests/ProcessTests",
                    swiftSettings: [.enableExperimentalFeature("Lifetimes"), .unsafeFlags(["-enable-testing"])]),
    ],
    swiftLanguageModes: [.v5]
)
