// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
// For the tests on the build machine, of what needs no kernel: what each system call makes of
// its words, and what an answer makes of the frame. The kernel's build is CMakeLists.txt.
import PackageDescription

let package = Package(
    name: "contract",
    dependencies: [
        .package(path: "../foundation"), .package(path: "../core"), .package(path: "../lib/signals"),
        .package(path: "../services/process"), .package(path: "../services/vfs"),
    ],
    targets: [
        .target(name: "ABI", path: "abi", sources: ["SyscallWords.swift", "Ioctl.swift"]),
        .target(name: "SystemCalls", dependencies: [
            "ABI", .product(name: "KernelFoundation", package: "foundation"), .product(name: "Core", package: "core"),
            .product(name: "Signals", package: "signals"), .product(name: "Processes", package: "process"),
            .product(name: "Vfs", package: "vfs"),
        ], path: "syscall", sources: ["Convention.swift", "Outcome.swift", "Decoding.swift", "decode"],
                swiftSettings: [
                    .enableExperimentalFeature("Lifetimes"), .strictMemorySafety(),
                    .unsafeFlags(["-O", "-enable-testing"]),
                ]),
        .testTarget(name: "SystemCallTests", dependencies: [
            "SystemCalls", "ABI", .product(name: "KernelFoundation", package: "foundation"),
            .product(name: "Core", package: "core"), .product(name: "Signals", package: "signals"),
            .product(name: "Processes", package: "process"), .product(name: "Vfs", package: "vfs"),
        ], path: "syscall/Tests/SystemCallTests",
                    swiftSettings: [.enableExperimentalFeature("Lifetimes"), .unsafeFlags(["-enable-testing"])]),
    ],
    swiftLanguageModes: [.v5]
)
