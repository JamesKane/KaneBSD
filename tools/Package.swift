// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
import PackageDescription

let package = Package(
    name: "kb",
    // For core's tests, which write dumps and read them back.
    products: [.library(name: "KBCore", targets: ["KBCore"])],
    targets: [
        .target(name: "KBCore"),
        .executableTarget(name: "kb", dependencies: ["KBCore"]),
        .testTarget(name: "KBCoreTests", dependencies: ["KBCore"]),
    ],
    swiftLanguageModes: [.v6]
)
