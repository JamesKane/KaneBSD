// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
// For the tests on the build machine, of the frames of all three ISAs. The kernel's build is
// CMakeLists.txt.
import PackageDescription

let package = Package(
    name: "program",
    products: [.library(name: "SignalFrame", targets: ["SignalFrame"])],
    dependencies: [
        .package(path: "../../foundation"), .package(path: "../../arch"), .package(path: "../../core"),
        .package(path: "../../lib/signals"),
    ],
    targets: [
        .target(name: "SignalFrame", dependencies: [
            .product(name: "KernelFoundation", package: "foundation"), .product(name: "Arch", package: "arch"),
            .product(name: "Core", package: "core"), .product(name: "Signals", package: "signals"),
        ], path: ".", exclude: ["CMakeLists.txt", "Tests", "ProgramSignals.swift"],
                swiftSettings: [
                    .enableExperimentalFeature("Lifetimes"), .strictMemorySafety(),
                    .unsafeFlags(["-enable-testing"]),
                ]),
        .testTarget(name: "SignalFrameTests", dependencies: [
            "SignalFrame", .product(name: "KernelFoundation", package: "foundation"),
            .product(name: "Arch", package: "arch"), .product(name: "Core", package: "core"),
            .product(name: "Signals", package: "signals"),
        ], path: "Tests/SignalFrameTests",
                    swiftSettings: [.enableExperimentalFeature("Lifetimes"), .unsafeFlags(["-enable-testing"])]),
    ],
    swiftLanguageModes: [.v5]
)
