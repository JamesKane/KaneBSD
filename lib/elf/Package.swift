// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
// For the tests on the build machine. The kernel's build is CMakeLists.txt.
import PackageDescription

let package = Package(
    name: "elf",
    products: [.library(name: "Elf", targets: ["Elf"])],
    dependencies: [.package(path: "../../foundation")],
    targets: [
        .target(name: "Elf", dependencies: [.product(name: "KernelFoundation", package: "foundation")], path: ".",
                exclude: ["CMakeLists.txt", "Tests"],
                swiftSettings: [
                    .enableExperimentalFeature("Lifetimes"), .strictMemorySafety(),
                    .unsafeFlags(["-O", "-enable-testing"]),
                ]),
        .testTarget(name: "ElfTests", dependencies: ["Elf", .product(name: "KernelFoundation", package: "foundation")],
                    path: "Tests/ElfTests",
                    swiftSettings: [.enableExperimentalFeature("Lifetimes"), .unsafeFlags(["-enable-testing"])]),
    ],
    swiftLanguageModes: [.v5]
)
