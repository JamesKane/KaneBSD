// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
// For the tests on the build machine. The kernel's build is CMakeLists.txt.
import PackageDescription

let package = Package(
    name: "machine",
    products: [.library(name: "Machine", targets: ["Machine"])],
    dependencies: [.package(path: "../foundation")],
    targets: [
        .target(name: "Machine", dependencies: [.product(name: "KernelFoundation", package: "foundation")], path: ".",
                exclude: ["CMakeLists.txt", "Tests"],
                swiftSettings: [
                    .enableExperimentalFeature("Lifetimes"), .strictMemorySafety(),
                    .unsafeFlags(["-O", "-enable-testing"]),
                ]),
        .testTarget(name: "MachineTests", dependencies: ["Machine"], path: "Tests/MachineTests",
                    swiftSettings: [.enableExperimentalFeature("Lifetimes"), .unsafeFlags(["-enable-testing"])]),
    ],
    swiftLanguageModes: [.v5]
)
