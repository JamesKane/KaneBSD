// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Testing
@testable import Signals

private func signal(_ number: Int32) -> Signal { Signal(number)! }
private func set(_ numbers: Int32...) -> SignalSet {
    numbers.reduce(into: .none) { $0.insert(signal($1)) }
}

private let byDefault = SignalAction()
private let ignored = SignalAction(handler: 1)
private let caught = SignalAction(handler: 0x1000)

// One signal of each of `sigproptbl`'s kinds.
private let hangup: Int32 = 1, segfault: Int32 = 11, kill: Int32 = 9, urgent: Int32 = 16
private let stop: Int32 = 17, terminalStop: Int32 = 18, resume: Int32 = 19, child: Int32 = 20

private struct TakingCase {
    let number: Int32
    let action: SignalAction
    let condition: SignalCondition
    let expected: Taking
    init(_ number: Int32, _ action: SignalAction, _ condition: SignalCondition, _ expected: Taking) {
        self.number = number
        self.action = action
        self.condition = condition
        self.expected = expected
    }
}

@Test func takingAgainstStock() {
    let cases: [TakingCase] = [
        // sigprocess: the action `SIG_DFL`.
        TakingCase(hangup, byDefault, .none, .end(hasCore: false)),
        TakingCase(segfault, byDefault, .none, .end(hasCore: true)),
        TakingCase(kill, byDefault, .none, .end(hasCore: false)),
        TakingCase(stop, byDefault, .none, .stop),
        TakingCase(terminalStop, byDefault, .none, .stop),
        TakingCase(urgent, byDefault, .none, .discard),
        TakingCase(child, byDefault, .none, .discard),
        TakingCase(resume, byDefault, .none, .discard),
        // sigprocess: "Don't take default actions on system processes."
        TakingCase(kill, byDefault, .system, .discard),
        TakingCase(segfault, byDefault, .system, .discard),
        TakingCase(stop, byDefault, .system, .discard),
        TakingCase(hangup, caught, .system, .handle),
        // sigprocess: `PGRP_ORPHANED` and `SIGPROP_TTYSTOP`.
        TakingCase(terminalStop, byDefault, .orphaned, .discard),
        TakingCase(21, byDefault, .orphaned, .discard),
        TakingCase(22, byDefault, .orphaned, .discard),
        TakingCase(stop, byDefault, .orphaned, .stop),
        TakingCase(terminalStop, caught, .orphaned, .handle),
        TakingCase(hangup, byDefault, .orphaned, .end(hasCore: false)),
        // sigprocess: `P2_WEXIT`.
        TakingCase(hangup, caught, .exiting, .discard),
        TakingCase(kill, byDefault, .exiting, .discard),
        TakingCase(stop, byDefault, .exiting, .discard),
        // issignal: `SIG_STOPSIGMASK` for `P_PPWAIT`, whatever the action is.
        TakingCase(stop, byDefault, .borrowing, .hold),
        TakingCase(terminalStop, caught, .borrowing, .hold),
        TakingCase(terminalStop, byDefault, [.borrowing, .orphaned], .hold),
        TakingCase(hangup, byDefault, .borrowing, .end(hasCore: false)),
        TakingCase(resume, caught, .borrowing, .handle),
        // sigprocess: `ps_sigignore`, and `SIG_IGN`.
        TakingCase(hangup, ignored, .none, .discard),
        TakingCase(resume, ignored, .none, .discard),
        TakingCase(stop, caught, .none, .handle),
        TakingCase(child, caught, .none, .handle),
        TakingCase(resume, caught, .none, .handle),
        // A stopped process's threads are suspended: only `SIGKILL` moves them (tdsendsignal).
        TakingCase(hangup, byDefault, .stopped, .hold),
        TakingCase(hangup, caught, .stopped, .hold),
        TakingCase(kill, byDefault, .stopped, .end(hasCore: false)),
        TakingCase(stop, byDefault, .stopped, .discard),
        TakingCase(terminalStop, caught, .stopped, .hold),
        TakingCase(hangup, ignored, .stopped, .discard),
    ]
    for one in cases {
        #expect(taking(signal(one.number), one.action, one.condition) == one.expected,
                "signal \(one.number), handler \(one.action.handler), condition \(one.condition.rawValue)")
    }
}

extension SignalCondition: ExpressibleByArrayLiteral {
    public init(arrayLiteral elements: SignalCondition...) {
        self = elements.reduce(.none) { $0 | $1 }
    }
}

private func next(
    own: SignalSet = .none, process: SignalSet = .none, blocked: SignalSet = .none, _ condition: SignalCondition = .none,
    actions: [Int32: SignalAction] = [:]
) -> (Int32?, Taking?, SignalSet) {
    let found = nextSignal(own: own, process: process, blocked: blocked, condition) { actions[$0.rawValue] ?? byDefault }
    return (found.signal?.rawValue, found.signal == nil ? nil : found.taking, found.discarded)
}

/// issignal: the thread's and the process's together, less its mask, lowest number first.
@Test func nextAgainstStock() {
    #expect(next() == (nil, nil, .none))
    #expect(next(own: set(15), process: set(2)) == (2, .end(hasCore: false), .none))
    #expect(next(own: set(2), process: set(15)) == (2, .end(hasCore: false), .none))
    #expect(next(process: set(2, 15), blocked: set(2)) == (15, .end(hasCore: false), .none))
    #expect(next(process: set(9, 17), blocked: .all) == (9, .end(hasCore: false), .none))
    #expect(next(process: set(2, 70), blocked: set(2)) == (70, .end(hasCore: false), .none))
    // `SIGSTATUS_IGNORE`: deleted, and the next one looked at. Nothing above the one that is
    // taken is touched.
    #expect(next(process: set(1, 2, 20, 23), actions: [1: ignored]) == (2, .end(hasCore: false), set(1)))
    #expect(next(own: set(1), process: set(16, 20), actions: [1: caught]) == (1, .handle, .none))
    #expect(next(own: set(23), process: set(16, 20)) == (nil, nil, set(16, 20, 23)))
    #expect(next(own: set(31), process: set(17, 18, 21, 22), .borrowing, actions: [18: caught])
        == (31, .end(hasCore: false), .none))
    #expect(next(process: set(18, 30), .orphaned) == (30, .end(hasCore: false), set(18)))
    #expect(next(process: set(1, 9, 17), .stopped) == (9, .end(hasCore: false), .none))
    #expect(next(process: set(1, 17, 30), .stopped, actions: [30: caught]) == (nil, nil, set(17)))
}

private struct PostCase {
    let number: Int32
    let action: SignalAction
    var isBlocked = false
    var condition: SignalCondition = .none
    var removes = SignalSet.none
    var keeps = true, notifies = true, resumes = false
}

private let stops = set(17, 18, 21, 22)
private let continues = set(19)

@Test func postingAgainstStock() {
    let nothing = (keeps: false, notifies: false)
    func gone(_ number: Int32, _ action: SignalAction, _ condition: SignalCondition = .none,
              isBlocked: Bool = false, removes: SignalSet = .none) -> PostCase {
        PostCase(number: number, action: action, isBlocked: isBlocked, condition: condition, removes: removes,
                 keeps: nothing.keeps, notifies: nothing.notifies)
    }
    let cases: [PostCase] = [
        PostCase(number: hangup, action: byDefault),
        PostCase(number: hangup, action: caught),
        PostCase(number: hangup, action: byDefault, isBlocked: true, notifies: false),
        // tdsendsignal: `ps_sigignore` is looked at first, also for a blocked one. An ignored
        // stop withdraws no continue.
        gone(hangup, ignored),
        gone(hangup, ignored, isBlocked: true),
        gone(child, byDefault),
        gone(urgent, byDefault),
        gone(terminalStop, ignored),
        PostCase(number: child, action: caught),
        // tdsendsignal: zombies; and an exiting process's queue is flushed.
        gone(hangup, caught, .exiting),
        gone(resume, caught, .exiting),
        // tdsendsignal: `SIGPROP_CONT` removes the stops, `SIGPROP_STOP` the `SIGCONT`.
        gone(resume, byDefault, removes: stops),
        gone(resume, ignored, removes: stops),
        PostCase(number: resume, action: caught, removes: stops),
        PostCase(number: resume, action: byDefault, isBlocked: true, removes: stops, notifies: false),
        PostCase(number: stop, action: byDefault, removes: continues),
        PostCase(number: stop, action: byDefault, isBlocked: true, removes: continues, notifies: false),
        // The orphaned group: discarded with `SIG_DFL` only, and the `SIGCONT` stays.
        gone(terminalStop, byDefault, .orphaned),
        PostCase(number: terminalStop, action: caught, condition: .orphaned, removes: continues),
        PostCase(number: terminalStop, action: byDefault, isBlocked: true, condition: .orphaned, removes: continues,
                 notifies: false),
        PostCase(number: stop, action: byDefault, condition: .orphaned, removes: continues),
        // `P_PPWAIT`: it stays on the queue, and nobody is woken.
        PostCase(number: terminalStop, action: byDefault, condition: .borrowing, removes: continues, notifies: false),
        PostCase(number: terminalStop, action: caught, condition: .borrowing, removes: continues),
        // A stopped process. `SIGKILL` and `SIGCONT` make it go on.
        PostCase(number: kill, action: byDefault, condition: .stopped, resumes: true),
        PostCase(number: resume, action: byDefault, condition: .stopped, removes: stops, keeps: false,
                 notifies: false, resumes: true),
        PostCase(number: resume, action: ignored, condition: .stopped, removes: stops, keeps: false,
                 notifies: false, resumes: true),
        PostCase(number: resume, action: caught, condition: .stopped, removes: stops, resumes: true),
        PostCase(number: resume, action: byDefault, isBlocked: true, condition: .stopped, removes: stops,
                 notifies: false, resumes: true),
        // "Already stopped, don't need to stop again", also with a handler.
        gone(stop, byDefault, .stopped, removes: continues),
        gone(terminalStop, caught, .stopped, removes: continues),
        PostCase(number: stop, action: byDefault, isBlocked: true, condition: .stopped, removes: continues,
                 notifies: false),
        PostCase(number: hangup, action: byDefault, condition: .stopped),
    ]
    for one in cases {
        let posted = posting(signal(one.number), one.action, isBlocked: one.isBlocked, one.condition)
        let expected = Posted(removes: one.removes, keeps: one.keeps, notifies: one.notifies, resumes: one.resumes)
        #expect(posted == expected,
                "signal \(one.number), handler \(one.action.handler), blocked \(one.isBlocked), condition \(one.condition.rawValue): \(posted)")
    }
}

/// xorshift, so that a failure comes again.
private struct Random: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return state
    }
}

/// Stock's way of keeping the actions: `ps_sigignore` and `ps_sigcatch`, which
/// `kern_sigaction` fills and `siginit` begins.
private struct PlainModel {
    var ignore: Set<Int32> = [16, 20, 23, 28, 29]
    var catches: Set<Int32> = []
    var pending: [Int32] = []

    static let stopping: Set<Int32> = [17, 18, 21, 22]
    static let ignoredByDefault: Set<Int32> = [16, 19, 20, 23, 28, 29]

    mutating func act(_ number: Int32, _ handler: UInt64) {
        if handler == 1 || (handler == 0 && Self.ignoredByDefault.contains(number)) {
            pending.removeAll { $0 == number }
            if number != 19 { ignore.insert(number) }
            catches.remove(number)
        } else {
            ignore.remove(number)
            if handler == 0 { catches.remove(number) } else { catches.insert(number) }
        }
    }

    mutating func post(_ number: Int32, blocked: Set<Int32>, orphaned: Bool) {
        if ignore.contains(number) { return }
        let isHeld = blocked.contains(number), isCaught = catches.contains(number)
        if number == 19 {
            pending.removeAll { Self.stopping.contains($0) }
        } else if Self.stopping.contains(number) {
            if number != 17 && orphaned && !isHeld && !isCaught { return }
            pending.removeAll { $0 == 19 }
        }
        // `tdsigwakeup`: a `SIGCONT` with no action for it goes at once.
        if number == 19 && !isHeld && !isCaught { return }
        pending.append(number)
    }

    /// What `issignal` returns, after it has deleted what it ignores. Stops are done here.
    mutating func look(blocked: Set<Int32>, orphaned: Bool) -> Int32? {
        while let number = pending.filter({ !blocked.contains($0) }).min() {
            if !ignore.contains(number) {
                if catches.contains(number) { return number }
                if Self.stopping.contains(number) {
                    if number == 17 || !orphaned { return number }
                } else if !Self.ignoredByDefault.contains(number) {
                    return number
                }
            }
            pending.removeAll { $0 == number }
        }
        return nil
    }
}

extension Actions {
    /// Posts, actions and looks at random, against the model above.
    @Test func randomRunsAgainstStock() throws {
        var random = Random(state: 0x9e3779b97f4a7c15)
        let numbers: [Int32] = [1, 2, 9, 11, 15, 16, 17, 18, 19, 20, 21, 30, 40, 100]
        for run in 0..<3000 {
            var actions = try SignalActions()
            var model = PlainModel()
            var queue: [Int32] = []
            var blocked: Set<Int32> = []
            let orphaned = run % 2 == 0
            let condition: SignalCondition = orphaned ? .orphaned : .none
            var mask: SignalSet { blocked.reduce(into: .none) { $0.insert(signal($1)) } }
            for _ in 0..<60 {
                let number = numbers.randomElement(using: &random)!
                switch Int.random(in: 0..<8, using: &random) {
                case 0:
                    let handler = UInt64.random(in: 0...2, using: &random)
                    if number == 9 || number == 17 { continue }
                    let thrown = try actions.set(SignalAction(handler: handler), for: signal(number), isFirstProcess: false)
                    queue.removeAll { thrown.contains(signal($0)) }
                    model.act(number, handler)
                case 1:
                    if number == 9 || number == 17 { continue }
                    if blocked.remove(number) == nil { blocked.insert(number) }
                case 2:
                    let found = nextSignal(
                        own: .none, process: queue.reduce(into: .none) { $0.insert(signal($1)) }, blocked: mask, condition
                    ) { actions[$0] }
                    queue.removeAll { found.discarded.contains(signal($0)) }
                    let expected = model.look(blocked: blocked, orphaned: orphaned)
                    #expect(found.signal?.rawValue == expected, "run \(run)")
                    if let taken = found.signal {
                        queue.remove(at: queue.firstIndex(of: taken.rawValue)!)
                        model.pending.remove(at: model.pending.firstIndex(of: taken.rawValue)!)
                    }
                default:
                    let posted = posting(signal(number), actions[signal(number)], isBlocked: blocked.contains(number), condition)
                    queue.removeAll { posted.removes.contains(signal($0)) }
                    if posted.keeps { queue.append(number) }
                    model.post(number, blocked: blocked, orphaned: orphaned)
                }
                #expect(queue == model.pending, "run \(run), signal \(number)")
                if queue != model.pending { return }
            }
        }
    }

    /// kern_sigaction: what is thrown away, and what is kept of the action.
    @Test func sigaction() throws {
        var actions = try SignalActions()
        // A process that has set nothing: `ps_sigintr` is empty, so `SA_RESTART` is reported.
        #expect(actions[.interrupt] == SignalAction(flags: .restart))
        #expect(try actions.set(ignored, for: .interrupt, isFirstProcess: false) == set(2))
        #expect(try actions.set(byDefault, for: .interrupt, isFirstProcess: false) == .none)
        #expect(try actions.set(byDefault, for: .child, isFirstProcess: false) == set(20))
        #expect(try actions.set(byDefault, for: .resume, isFirstProcess: false) == set(19))
        #expect(try actions.set(caught, for: .child, isFirstProcess: false) == .none)
        #expect(throws: Errno.EINVAL) { _ = try actions.set(caught, for: .kill, isFirstProcess: false) }
        let flags: SignalFlags = .noChildWait | .noChildStop
        _ = try actions.set(SignalAction(handler: 0x1000, flags: flags), for: .child, isFirstProcess: false)
        var (leaves, hears) = (actions.leavesNoZombies, actions.hearsOfStops)
        #expect(leaves && !hears)
        // "PID 1 itself is forbidden to set SA_NOCLDWAIT."
        _ = try actions.set(SignalAction(handler: 0x1000, flags: flags), for: .child, isFirstProcess: true)
        (leaves, hears) = (actions.leavesNoZombies, actions.hearsOfStops)
        #expect(!leaves && !hears)
        _ = try actions.set(ignored, for: .child, isFirstProcess: false)
        (leaves, hears) = (actions.leavesNoZombies, actions.hearsOfStops)
        #expect(leaves && hears)
    }

    /// execsigs, sig_drop_caught and sigdflt.
    @Test func execution() throws {
        var actions = try SignalActions()
        let kept = SignalAction(handler: 0x1000, flags: .onStack | .noDefer | .information, mask: set(3))
        for number: Int32 in [1, 19, 20, 23, 30] {
            _ = try actions.set(kept, for: signal(number), isFirstProcess: false)
        }
        _ = try actions.set(ignored, for: .interrupt, isFirstProcess: false)
        var spawned = try actions.copy()
        #expect(spawned.dropCaught() == set(19, 20, 23))
        #expect(actions.resetForExecution() == set(19, 20, 23))
        for number: Int32 in [1, 19, 20, 23, 30] {
            // The mask and the other flags stay, and `sigaction` reports them to the new program.
            let now = actions[signal(number)]
            #expect(now == SignalAction(flags: .onStack | .noDefer, mask: set(3)), "signal \(number)")
        }
        let interrupt = actions[.interrupt]
        #expect(interrupt.isIgnore)

        // An ignored `SIGCHLD` becomes the default, and children become zombies again.
        _ = try actions.set(SignalAction(handler: 1, flags: .noChildStop), for: .child, isFirstProcess: false)
        _ = actions.resetForExecution()
        var (child, leaves, hears) = (actions[.child], actions.leavesNoZombies, actions.hearsOfStops)
        #expect(child.isDefault && !leaves && !hears)
        _ = try actions.set(SignalAction(handler: 0x1000, flags: .noChildWait), for: .child, isFirstProcess: false)
        _ = actions.resetForExecution()
        (child, leaves, hears) = (actions[.child], actions.leavesNoZombies, actions.hearsOfStops)
        #expect(child.isDefault && !leaves && hears)
    }

    /// postsig_done.
    @Test func delivery() throws {
        var actions = try SignalActions()
        _ = try actions.set(SignalAction(handler: 0x1000, mask: set(3, 9)), for: .interrupt, isFirstProcess: false)
        var (action, mask) = actions.deliver(.interrupt, mask: set(15))
        #expect(action.handler == 0x1000 && mask == set(2, 3, 15))
        let flags: SignalFlags = .noDefer | .resetHandler | .information
        _ = try actions.set(SignalAction(handler: 0x2000, flags: flags), for: .interrupt, isFirstProcess: false)
        (action, mask) = actions.deliver(.interrupt, mask: set(15))
        #expect(action.handler == 0x2000 && action.flags == flags && mask == set(15))
        let after = actions[.interrupt]
        #expect(after == SignalAction(flags: .noDefer | .resetHandler))
    }
}
