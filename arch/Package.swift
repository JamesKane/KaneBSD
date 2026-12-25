// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
// For the tests on the build machine, of the files here that need no CPU of their own. The
// kernel's build is CMakeLists.txt.
import PackageDescription

let package = Package(
    name: "arch",
    products: [.library(name: "Arch", targets: ["Arch"])],
    dependencies: [.package(path: "../foundation")],
    targets: [
        .target(name: "Arch", dependencies: [.product(name: "KernelFoundation", package: "foundation")], path: ".",
                sources: ["AddressMap.swift", "CpuTable.swift", "PageFault.swift", "PageTable.swift", "PageTable+AMD64.swift",
                          "PageTable+ARM64.swift", "PageTable+RISCV64.swift",
                          "Protection.swift", "UserPageTable.swift", "UserRules.swift"],
                swiftSettings: [.strictMemorySafety(), .unsafeFlags(["-enable-testing"])]),
        .testTarget(name: "ArchTests", dependencies: ["Arch"], path: "Tests/ArchTests"),
    ],
    swiftLanguageModes: [.v5]
)
