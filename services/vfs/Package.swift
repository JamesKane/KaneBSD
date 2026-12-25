// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
// For the models on the build machine, of the files here that are written against a world.
// The kernel's build is CMakeLists.txt.
import PackageDescription

let package = Package(
    name: "vfs",
    products: [.library(name: "Vfs", targets: ["Vfs"])],
    dependencies: [.package(path: "../../foundation"), .package(path: "../../core")],
    targets: [
        .target(name: "Vfs", dependencies: [
            .product(name: "KernelFoundation", package: "foundation"), .product(name: "Core", package: "core"),
        ], path: ".", sources: ["Gates.swift", "Life.swift", "Name.swift", "Path.swift", "Refusal.swift", "Tree.swift",
                          "TreeRename.swift"],
                // As for `Core`: a model's thread can stop anywhere in this code.
                swiftSettings: [
                    .enableExperimentalFeature("Lifetimes"), .strictMemorySafety(),
                    .unsafeFlags(["-enable-testing", "-enforce-exclusivity=unchecked"]),
                ]),
    ],
    swiftLanguageModes: [.v5]
)
