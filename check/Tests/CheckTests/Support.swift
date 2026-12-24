// SPDX-License-Identifier: BSD-2-Clause
import Check
import Foundation
import Testing

/// Runs a model and holds it to what it must do: pass (nil), or fail that way.
/// CHECK_COUNTS=1 prints each run's size.
@discardableResult
func verify(_ name: String, _ expected: Failure?, plant: Plant = Plant(),
            at location: SourceLocation = #_sourceLocation, _ setup: (Model) -> Void) -> Report {
    let clock = ContinuousClock()
    let began = clock.now
    let result = Checker.check(name, plant: plant, setup)
    let time = clock.now - began
    if ProcessInfo.processInfo.environment["CHECK_COUNTS"] != nil {
        print("COUNT \(result.failure.map { "\($0)" } ?? "ok") states=\(result.states) executions=\(result.executions) steps=\(result.trace.count) time=\(time) \(name)")
    }
    #expect(result.failure == expected, "\(result)", sourceLocation: location)
    return result
}

/// A model that must pass.
@discardableResult
func verify(_ name: String, plant: Plant = Plant(), at location: SourceLocation = #_sourceLocation,
            _ setup: (Model) -> Void) -> Report {
    verify(name, nil, plant: plant, at: location, setup)
}
