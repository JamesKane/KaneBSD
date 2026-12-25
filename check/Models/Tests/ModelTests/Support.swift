// SPDX-License-Identifier: BSD-2-Clause
import Check
import Foundation
import Testing

/// Runs a model and holds it to what it must do: pass (nil), or fail that way. Every run is
/// of all the executions that the model has: a bound that is met is a failure of its own.
/// CHECK_COUNTS=1 prints each run's size, and CHECK_TRACE=1 the schedule of each failure.
/// With `preemptions` the search is of the executions within that bound only.
/// `shorten` as in `Checker.check`; CHECK_SHORT=1 asks for the shortest schedule all the same.
@discardableResult
func verify(_ name: String, _ expected: Failure?, plant: String? = nil,
            shorten: Int = Checker.shortest, preemptions: Int? = nil, at location: SourceLocation = #_sourceLocation, _ setup: (Model) -> Void) -> Report {
    let clock = ContinuousClock()
    let began = clock.now
    let title = plant.map { "\(name), \($0)" } ?? name
    let environment = ProcessInfo.processInfo.environment
    let paths = environment["CHECK_SHORT"] != nil ? Checker.shortest : shorten
    let result = Checker.check(title, plant: Plant(plant.map { [$0] } ?? []), shorten: paths, preemptions: preemptions, setup)
    if environment["CHECK_COUNTS"] != nil {
        print("COUNT \(result.failure.map { "\($0)" } ?? "ok") states=\(result.states) executions=\(result.executions) pruned=\(result.pruned)"
              + " steps=\(result.trace.count) time=\(clock.now - began) \(title)")
        // Seen even when a later model is stopped from outside.
        fflush(nil)
    }
    if environment["CHECK_TRACE"] != nil, !result.ok { print(result) }
    #expect(result.failure == expected, "\(result)", sourceLocation: location)
    return result
}
