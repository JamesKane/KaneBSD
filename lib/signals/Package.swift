// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
// For the tests on the build machine. The kernel's build is CMakeLists.txt.
import PackageDescription

let package = Package(
    name: "signals",
    products: [.library(name: "Signals", targets: ["Signals"])],
    dependencies: [.package(path: "../../foundation")],
    targets: [
        .target(name: "Signals", dependencies: [.product(name: "KernelFoundation", package: "foundation")], path: ".",
                exclude: ["CMakeLists.txt", "Tests"],
                swiftSettings: [
                    .enableExperimentalFeature("Lifetimes"), .strictMemorySafety(),
                    .unsafeFlags(["-O", "-enable-testing"]),
                ]),
        .testTarget(name: "SignalsTests", dependencies: ["Signals", .product(name: "KernelFoundation", package: "foundation")],
                    path: "Tests/SignalsTests",
                    swiftSettings: [.enableExperimentalFeature("Lifetimes"), .unsafeFlags(["-enable-testing"])]),
    ],
    swiftLanguageModes: [.v5]
)
