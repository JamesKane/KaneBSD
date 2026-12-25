// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
// For the models on the build machine, of the file here that is written against what the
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
        ], path: ".", exclude: ["CMakeLists.txt"], sources: ["SignalSteps.swift"],
                // As for `Core`: a model's thread can stop anywhere in this code.
                swiftSettings: [
                    .enableExperimentalFeature("Lifetimes"), .strictMemorySafety(),
                    .unsafeFlags(["-enable-testing", "-enforce-exclusivity=unchecked"]),
                ]),
    ],
    swiftLanguageModes: [.v5]
)
