// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
// The kernel's own racing code, run by the checker. A package apart, so that the checker's
// tests do not need the kernel.
import PackageDescription

let fibers: SwiftSetting = .unsafeFlags(["-enforce-exclusivity=unchecked"])

let package = Package(
    name: "models",
    dependencies: [.package(path: ".."), .package(path: "../../core"), .package(path: "../../foundation"), .package(path: "../../arch")],
    targets: [
        .target(name: "CheckedWorld", dependencies: [
            .product(name: "Check", package: "check"), .product(name: "Core", package: "core"),
            .product(name: "Arch", package: "arch"), .product(name: "KernelFoundation", package: "foundation"),
        ], path: "World", swiftSettings: [fibers]),
        .testTarget(name: "ModelTests", dependencies: ["CheckedWorld"], path: "Tests/ModelTests", swiftSettings: [fibers]),
    ],
    swiftLanguageModes: [.v5]
)
