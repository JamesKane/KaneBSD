// SPDX-License-Identifier: BSD-3-Clause
// Copyright (c) 2026 James Kane. The conditions are in ../LICENSE.VectraOS.
// From VectraOS lib/check/Checker/Checker.swift, commit d011ec17a298bfc6fabf3e020d68fe56f838c2a8.
//
// The search: every order of the threads' operations, and every value each load
// may read, depth first, replaying each execution from the start. A state that
// was reached before is not explored again.

import CCheckContext

public enum Failure: Equatable, Sendable {
    /// `expect` or the final check.
    case assertion
    /// Two plain accesses that nothing orders.
    case race
    /// Threads that have not finished, and nothing can happen.
    case deadlock
    /// A switch to a thread that runs on a CPU, or has ended.
    case badSwitch
    /// An execution longer than `maxDepth`: most often a loop that should use `wait`.
    case tooDeep
    /// More than `maxStates` states, or `maxMemory`: the case is not small enough, or what its
    /// executions make is not let go (see `Model.atDrop`).
    case tooLarge
    /// The model did something that means nothing, or a plant that did nothing.
    case misuse
}

public struct Report: Sendable, CustomStringConvertible {
    public var name: String
    public var states = 0
    public var executions = 0
    /// Executions that reached the end.
    public var finals = 0
    public var failure: Failure?
    public var why = ""
    /// The operations of a failing execution, in order.
    public var trace: [String] = []
    public var ok: Bool { failure == nil }

    public var description: String {
        guard !ok else { return "\(name): ok, \(states) states, \(executions) executions" }
        let steps = trace.enumerated().map { "\n  \($0.offset + 1). \($0.element)" }
        return "\(name): \(why) (after \(states) states)" + steps.joined()
    }
}

public enum Checker {
    /// The search for a shorter failing execution gives up after this many.
    private static let shortest = 300_000
    /// How often the memory is looked at, in executions.
    private static let glance = 256

    /// Runs every execution of the model that `setup` makes. `setup` is called
    /// anew for each one. `maxMemory` is in bytes and for the whole process, with the
    /// models that run beside this one: a search must not take the computer down.
    public static func check(_ name: String, plant: Plant = Plant(), maxDepth: Int = 500,
                             maxStates: Int = 3_000_000, maxMemory: UInt64 = 4 << 30,
                             _ setup: (Model) -> Void) -> Report {
        let model = Model(plant)
        defer { model.stop() }
        var result = Report(name: name)
        var visited = Set<Fingerprint>()
        var path: [(choice: Int, count: Int)] = []
        var failed: [Int]?

        while failed == nil {
            model.start(tracing: false, setup)
            result.executions += 1
            if result.executions % glance == 1, check_peak_memory() > maxMemory {
                model.fail(.tooLarge, "more than \(maxMemory >> 20) MB of memory after \(result.executions) executions")
            }
            var depth = 0
            while model.failure == nil {
                if depth >= path.count, !visited.insert(model.fingerprint()).inserted { break }
                if visited.count > maxStates {
                    model.fail(.tooLarge, "more than \(maxStates) states")
                    break
                }
                let actions = model.actions()
                if actions.isEmpty {
                    model.finish()
                    if model.failure == nil { result.finals += 1 }
                    break
                }
                if depth >= maxDepth {
                    model.fail(.tooDeep, "no end within \(maxDepth) steps")
                    break
                }
                if depth == path.count { path.append((0, actions.count)) }
                model.apply(actions[path[depth].choice])
                depth += 1
            }
            if let failure = model.failure {
                (result.failure, result.why) = (failure.kind, failure.why)
                failed = path.prefix(depth).map(\.choice)
                break
            }
            while let last = path.last, last.choice + 1 >= last.count { path.removeLast() }
            guard !path.isEmpty else { break }
            path[path.count - 1].choice += 1
        }
        result.states = visited.count

        if var failed {
            if result.failure != .tooDeep, result.failure != .tooLarge,
               let shorter = search(model, setup, below: failed.count, maxMemory) {
                failed = shorter
            }
            // Once more, writing it down. The shortest failure may be another one.
            model.start(tracing: true, setup)
            for choice in failed {
                let actions = model.actions()
                model.apply(actions[choice])
            }
            if model.failure == nil, model.actions().isEmpty { model.finish() }
            if let failure = model.failure { (result.failure, result.why) = (failure.kind, failure.why) }
            // A loop that never ends is long, and its end says enough.
            result.trace = result.failure == .tooDeep ? model.trace.suffix(40) : model.trace
        }

        if result.ok { judgePlant(model, &result) }
        return result
    }

    /// Breadth first, so the first failure found has the fewest steps.
    private static func search(_ model: Model, _ setup: (Model) -> Void, below length: Int,
                               _ maxMemory: UInt64) -> [Int]? {
        var queue: [[Int]] = [[]]
        var next = 0
        var visited = Set<Fingerprint>()
        while next < queue.count, queue.count < shortest {
            let path = queue[next]
            queue[next] = []
            next += 1
            if next % glance == 0, check_peak_memory() > maxMemory { return nil }
            model.start(tracing: false, setup)
            for choice in path {
                let actions = model.actions()
                model.apply(actions[choice])
            }
            if model.failure != nil { return path }
            if !visited.insert(model.fingerprint()).inserted { continue }
            let actions = model.actions()
            if actions.isEmpty {
                model.finish()
                if model.failure != nil { return path }
            } else if path.count < length {
                for choice in actions.indices { queue.append(path + [choice]) }
            }
        }
        return nil
    }

    /// A plant that nothing read would let a passing run look like a proof.
    private static func judgePlant(_ model: Model, _ result: inout Report) {
        let unread = model.plant.mutations.subtracting(model.consulted)
        let idle = Set(model.plant.weakened.keys).subtracting(model.weakeningsUsed)
        if !unread.isEmpty {
            (result.failure, result.why) = (.misuse, "no thread asked for the mutation \(unread.sorted())")
        } else if !idle.isEmpty {
            (result.failure, result.why) = (.misuse, "the weakening of thread \(idle.sorted()) changed nothing")
        }
    }
}
