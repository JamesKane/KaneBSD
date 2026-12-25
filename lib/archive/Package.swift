// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
// For the tests on the build machine. The kernel's build is CMakeLists.txt.
import PackageDescription

let package = Package(
    name: "archive",
    products: [.library(name: "Archive", targets: ["Archive"])],
    dependencies: [.package(path: "../../foundation")],
    targets: [
        .target(name: "Archive", dependencies: [.product(name: "KernelFoundation", package: "foundation")], path: ".",
                exclude: ["CMakeLists.txt", "Tests"],
                swiftSettings: [
                    .enableExperimentalFeature("Lifetimes"), .strictMemorySafety(),
                    .unsafeFlags(["-O", "-enable-testing"]),
                ]),
        .testTarget(name: "ArchiveTests", dependencies: ["Archive", .product(name: "KernelFoundation", package: "foundation")],
                    path: "Tests/ArchiveTests",
                    swiftSettings: [.enableExperimentalFeature("Lifetimes"), .unsafeFlags(["-enable-testing"])]),
    ],
    swiftLanguageModes: [.v5]
)
