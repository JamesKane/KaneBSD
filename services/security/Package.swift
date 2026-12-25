// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
// For the tests on the build machine. The kernel's build is CMakeLists.txt.
import PackageDescription

let package = Package(
    name: "security",
    products: [.library(name: "Security", targets: ["Security"])],
    dependencies: [.package(path: "../../foundation")],
    targets: [
        .target(name: "Security", dependencies: [.product(name: "KernelFoundation", package: "foundation")], path: ".",
                exclude: ["CMakeLists.txt", "Tests"],
                swiftSettings: [
                    .enableExperimentalFeature("Lifetimes"), .strictMemorySafety(), .define("KANE_DEBUG"),
                    .unsafeFlags(["-O", "-enable-testing"]),
                ]),
        .testTarget(name: "SecurityTests", dependencies: ["Security"], path: "Tests/SecurityTests",
                    swiftSettings: [.enableExperimentalFeature("Lifetimes"), .unsafeFlags(["-enable-testing"])]),
    ],
    swiftLanguageModes: [.v5]
)
