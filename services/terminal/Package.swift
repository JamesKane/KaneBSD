// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
// For the tests and models on the build machine: the line discipline, and the terminal's
// waits. The kernel's build is CMakeLists.txt, which has the rest.
import PackageDescription

let package = Package(
    name: "terminal",
    products: [.library(name: "TerminalDiscipline", targets: ["TerminalDiscipline"])],
    dependencies: [.package(path: "../../foundation"), .package(path: "../../core"), .package(path: "../../lib/signals")],
    targets: [
        .target(name: "TerminalDiscipline", dependencies: [
            .product(name: "KernelFoundation", package: "foundation"), .product(name: "Core", package: "core"),
            .product(name: "Signals", package: "signals"),
        ], path: ".", exclude: ["CMakeLists.txt", "Tests"],
                sources: ["Termios.swift", "Queues.swift", "Width.swift", "Discipline.swift", "TtySteps.swift"],
                // As for `Core`: a model's thread can stop anywhere in this code.
                swiftSettings: [
                    .enableExperimentalFeature("Lifetimes"), .strictMemorySafety(),
                    .unsafeFlags(["-O", "-enable-testing", "-enforce-exclusivity=unchecked"]),
                ]),
        .testTarget(name: "TerminalTests", dependencies: [
            "TerminalDiscipline", .product(name: "KernelFoundation", package: "foundation"),
            .product(name: "Signals", package: "signals"),
        ], path: "Tests/TerminalTests",
                    swiftSettings: [.enableExperimentalFeature("Lifetimes"), .unsafeFlags(["-enable-testing"])]),
    ],
    swiftLanguageModes: [.v5]
)
