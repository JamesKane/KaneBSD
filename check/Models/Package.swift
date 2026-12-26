// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
// The kernel's own racing code, run by the checker. A package apart, so that the checker's
// tests do not need the kernel.
import PackageDescription

// Optimised in debug builds too, as `Check` is: a model replays its code for every state.
let fibers: SwiftSetting = .unsafeFlags(["-enforce-exclusivity=unchecked", "-O"])

let package = Package(
    name: "models",
    dependencies: [.package(path: ".."), .package(path: "../../core"), .package(path: "../../foundation"), .package(path: "../../arch"),
        .package(path: "../../services/vfs")],
    targets: [
        .target(name: "CheckedWorld", dependencies: [
            .product(name: "Check", package: "check"), .product(name: "Core", package: "core"),
            .product(name: "Arch", package: "arch"), .product(name: "KernelFoundation", package: "foundation"),
        ], path: "World", swiftSettings: [fibers]),
        .testTarget(name: "ModelTests", dependencies: ["CheckedWorld", .product(name: "Vfs", package: "vfs")], path: "Tests/ModelTests",
                    swiftSettings: [fibers, .enableExperimentalFeature("Lifetimes")]),
    ],
    swiftLanguageModes: [.v5]
)

// The steps of signals, for the models in SignalModels.swift.
package.dependencies += [.package(path: "../../services/process"), .package(path: "../../lib/signals")]
package.targets[1].dependencies += [.product(name: "Processes", package: "process"), .product(name: "Signals", package: "signals")]

// The console's ring and the terminal's steps, for TerminalModels.swift.
package.dependencies += [.package(path: "../../services/terminal")]
package.targets[1].dependencies += [.product(name: "TerminalDiscipline", package: "terminal")]
