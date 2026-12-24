// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
// For the tests on the build machine. The kernel's build is CMakeLists.txt.
import PackageDescription

let package = Package(
    name: "foundation",
    products: [.library(name: "KernelFoundation", targets: ["KernelFoundation"])],
    targets: [
        .systemLibrary(name: "CFoundation", path: "include"),
        .target(name: "KernelFoundation", dependencies: ["CFoundation"], path: ".",
                exclude: ["CMakeLists.txt", "Tests", "include"],
                swiftSettings: [
                    .enableExperimentalFeature("RawLayout"), .enableExperimentalFeature("Lifetimes"),
                    .strictMemorySafety(), .unsafeFlags(["-O", "-enable-testing"]),
                ]),
        .testTarget(name: "KernelFoundationTests", dependencies: ["KernelFoundation", "CFoundation"],
                    path: "Tests/KernelFoundationTests",
                    swiftSettings: [.enableExperimentalFeature("Lifetimes"), .unsafeFlags(["-enable-testing"])]),
    ],
    swiftLanguageModes: [.v5]
)
