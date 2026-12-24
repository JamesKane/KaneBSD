// swift-tools-version: 6.2
// SPDX-License-Identifier: BSD-2-Clause
// A host tool: the model checker (docs/design/14-verification.md, Model checking).
import PackageDescription

// A model thread is a coroutine, and can stop inside an access to a variable.
// The runtime's exclusivity checks are kept per OS thread and would be confused.
let fibers: SwiftSetting = .unsafeFlags(["-enforce-exclusivity=unchecked"])

let package = Package(
    name: "check",
    products: [.library(name: "Check", targets: ["Check"])],
    targets: [
        .target(name: "CCheckContext", path: "context"),
        // Optimised in debug builds too: the search is the whole cost of a model's test.
        .target(name: "Check", dependencies: ["CCheckContext"], path: "Check",
                swiftSettings: [fibers, .unsafeFlags(["-O"])]),
        .testTarget(name: "CheckTests", dependencies: ["Check"], path: "Tests/CheckTests",
                    swiftSettings: [fibers]),
    ],
    swiftLanguageModes: [.v6]
)
