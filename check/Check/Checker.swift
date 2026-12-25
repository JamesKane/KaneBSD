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
    /// Executions that the model cut off: see `Model.prune`.
    public var pruned = 0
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
    public static let shortest = 300_000
    /// How often the memory is looked at, in executions.
    private static let glance = 256

    /// Runs every execution of the model that `setup` makes. `setup` is called
    /// anew for each one. A failure is looked for again, breadth first, over at most
    /// `shorten` paths, so that its trace is short: each path is replayed, so for a model
    /// with long executions this is most of the time, and 0 does without it. `maxMemory` is in
    /// bytes and for the whole process, with the models that run beside this one: a search
    /// must not take the computer down.
    ///
    /// `preemptions` bounds the search, for a model that is too large to search whole: how
    /// often an execution may leave a CPU that could go on for another one. Taking an
    /// interrupt, and leaving a CPU that waits or has ended, are free. Every execution
    /// within the bound is run, and no other. No shorter failing one is then looked for.
    public static func check(_ name: String, plant: Plant = Plant(), maxDepth: Int = 500,
                             maxStates: Int = 3_000_000, shorten: Int = shortest,
                             maxMemory: UInt64 = 4 << 30, preemptions: Int? = nil,
                             _ setup: (Model) -> Void) -> Report {
        let model = Model(plant)
        defer { model.stop() }
        var result = Report(name: name)
        // Each state with the fewest preemptions that it was reached with.
        var visited: [Fingerprint: Int] = [:]
        var path: [(choice: Int, count: Int)] = []
        var failed: [Int]?

        while failed == nil {
            model.start(tracing: false, setup)
            result.executions += 1
            if result.executions % glance == 1, check_peak_memory() > maxMemory {
                model.fail(.tooLarge, "more than \(maxMemory >> 20) MB of memory after \(result.executions) executions")
            }
            var depth = 0
            var bound = Bound(preemptions)
            while model.failure == nil {
                // Before the state is remembered: another way to it may not be cut off.
                if model.isPruned {
                    result.pruned += 1
                    break
                }
                if depth >= path.count {
                    var state = model.fingerprint()
                    // What the bound allows from here depends on the CPU that went last.
                    if bound.limit != nil { state.a = state.a &* 31 &+ bound.last }
                    if let before = visited[state], before <= bound.used { break }
                    visited[state] = bound.used
                }
                if visited.count > maxStates {
                    model.fail(.tooLarge, "more than \(maxStates) states")
                    break
                }
                let actions = bound.allowed(model.actions())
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
                bound.take(actions[path[depth].choice], of: actions)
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
            if preemptions == nil, result.failure != .tooDeep, result.failure != .tooLarge,
               let shorter = search(model, setup, below: failed.count, paths: shorten, maxMemory) {
                failed = shorter
            }
            // Once more, writing it down. The shortest failure may be another one.
            model.start(tracing: true, setup)
            var bound = Bound(preemptions)
            for choice in failed {
                let actions = bound.allowed(model.actions())
                bound.take(actions[choice], of: actions)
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

    /// How far one execution is within the bound on preemptions.
    private struct Bound {
        let limit: Int?
        var used = 0
        /// The CPU that acted last.
        var last = -1

        init(_ limit: Int?) { self.limit = limit }

        private func goesOn(_ actions: [Action]) -> Bool { actions.contains { $0.cpu == last && !$0.interrupt } }

        func allowed(_ actions: [Action]) -> [Action] {
            guard let limit, used >= limit, goesOn(actions) else { return actions }
            return actions.filter { $0.cpu == last }
        }

        mutating func take(_ action: Action, of actions: [Action]) {
            if limit == nil { return }
            if action.cpu != last, goesOn(actions) { used += 1 }
            last = action.cpu
        }
    }

    /// Breadth first, so the first failure found has the fewest steps.
    private static func search(_ model: Model, _ setup: (Model) -> Void, below length: Int, paths: Int,
                               _ maxMemory: UInt64) -> [Int]? {
        var queue: [[Int]] = [[]]
        var next = 0
        var visited = Set<Fingerprint>()
        while next < queue.count, queue.count < paths {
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
            if model.isPruned { continue }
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
