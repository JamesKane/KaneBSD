// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
import PackageDescription

let package = Package(
    name: "kb",
    targets: [
        .target(name: "KBCore"),
        .executableTarget(name: "kb", dependencies: ["KBCore"]),
        .testTarget(name: "KBCoreTests", dependencies: ["KBCore"]),
    ],
    swiftLanguageModes: [.v6]
)
