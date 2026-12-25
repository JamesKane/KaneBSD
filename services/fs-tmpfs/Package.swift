// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
// For the tests on the build machine: the directories and the options, which are lib code.
// The kernel's build is CMakeLists.txt, which has the rest.
import PackageDescription

let package = Package(
    name: "fs-tmpfs",
    dependencies: [.package(path: "../../foundation"), .package(path: "../../lib/maps")],
    targets: [
        .target(name: "TmpFsDirectory",
                dependencies: [.product(name: "KernelFoundation", package: "foundation"), .product(name: "Maps", package: "maps")],
                path: ".",
                exclude: ["CMakeLists.txt", "Tests", "Data.swift", "Mounting.swift", "Node.swift", "Rename.swift",
                          "Root.swift", "TmpFs.swift"],
                sources: ["Directory.swift", "Options.swift"],
                swiftSettings: [
                    .enableExperimentalFeature("Lifetimes"), .strictMemorySafety(),
                    .unsafeFlags(["-O", "-enable-testing"]),
                ]),
        .testTarget(name: "TmpFsTests",
                    dependencies: ["TmpFsDirectory", .product(name: "KernelFoundation", package: "foundation"),
                                   .product(name: "Maps", package: "maps")],
                    path: "Tests/TmpFsTests",
                    swiftSettings: [.enableExperimentalFeature("Lifetimes"), .unsafeFlags(["-enable-testing"])]),
    ],
    swiftLanguageModes: [.v5]
)
