// SPDX-License-Identifier: BSD-2-Clause
//
// A world of plain Swift values for the steps of the tree, which are the kernel's. It does what
// the locks guard and records the signals. It decides nothing: the rules are in the steps, and
// what they should do is in Model.swift, which is written apart from them.
import CFoundation
import Core
import KernelFoundation
import Signals
@testable import Processes

// What the kernel supplies to the foundation, for the tests.
@_cdecl("memory_allocate") func hostAllocate(_ size: Int, _ alignment: Int) -> UnsafeMutableRawPointer? {
    UnsafeMutableRawPointer.allocate(byteCount: size, alignment: alignment)
}
@_cdecl("memory_free") func hostFree(_ pointer: UnsafeMutableRawPointer, _ size: Int, _ alignment: Int) {
    pointer.deallocate()
}
@_cdecl("console_write") func hostConsoleWrite(_ bytes: UnsafePointer<UInt8>, _ count: Int) {}
@_cdecl("stack_of") func hostStack(_ address: UInt64) -> memory_range { memory_range(low: 0, high: 0) }
@_cdecl("panic_begins") func hostPanicBegins() -> Bool { true }
@_cdecl("panic_reported") func hostPanicReported() {}

/// A signal that was sent: its number and the process, by its place.
struct Sent: Hashable, Comparable {
    var signal: Int32
    var to: Int
    static func < (left: Sent, right: Sent) -> Bool { (left.signal, left.to) < (right.signal, right.to) }
}

/// A process of the world. Its place in `processes` is its name, and is never used again.
struct Proc {
    var number: Int32
    var links = TreeLinks<Int, Int>()
    var group: Int? = nil
    var stage = ProcessStage.making
    var ended: Ended? = nil
    var childrensUsage = ResourceUsage()
    var user: UInt32 = 0
    var stopped: Signal? = nil
    var isStopWaited = false
    var isContinued = false
    var ignoresChildren = false
    var hasExecuted = false
    var isBorrowing = false
    var groupSignals: UInt64 = 0
    /// Whose queue its `SIGCHLD` record is on.
    var recordOn: Int? = nil
}

struct World: TreeFamily, ~Copyable {
    var processes: [Proc] = []
    var groups: [(number: Int32, session: Int, links: GroupLinks<Int, Int>)] = []
    var sessions: [(number: Int32, links: SessionLinks<Int>)] = []
    var ids: ProcessIds<Int, Int>
    /// The tree's list, newest first.
    var all: [Int] = []
    var sent: [Sent] = []
    /// Child and parent of each `SIGCHLD`.
    var told: [Sent] = []

    init(limit: Int32) {
        ids = try! ProcessIds(limit: limit)
    }

    static func context() -> Spinning {
        // Sound: a test is one thread, so what a spin lock would keep out is not there.
        unsafe Spinning()
    }

    // MARK: Making

    mutating func newProcess(_ number: Int32) -> Int {
        processes.append(Proc(number: number))
        return processes.count - 1
    }
    mutating func newSession(_ number: Int32) -> Int {
        sessions.append((number, SessionLinks()))
        return sessions.count - 1
    }
    mutating func newGroup(_ number: Int32, _ session: Int) -> Int {
        groups.append((number, session, GroupLinks()))
        return groups.count - 1
    }

    // MARK: TreeFamily

    mutating func withLinks<R>(_ member: Int, _ body: (inout TreeLinks<Int, Int>) -> R) -> R {
        precondition(processes[member].stage != .gone, "a process that is gone is named")
        return body(&processes[member].links)
    }
    mutating func withGroup<R>(_ group: Int, _ body: (inout GroupLinks<Int, Int>) -> R) -> R { body(&groups[group].links) }
    mutating func withSession<R>(_ session: Int, _ body: (inout SessionLinks<Int>) -> R) -> R {
        body(&sessions[session].links)
    }
    mutating func withIds<R>(_ body: (inout ProcessIds<Int, Int>) -> R) -> R { body(&ids) }
    mutating func number(of member: Int) -> Int32 { processes[member].number }
    mutating func number(ofGroup group: Int) -> Int32 { groups[group].number }
    mutating func number(ofSession session: Int) -> Int32 { sessions[session].number }
    mutating func session(of group: Int) -> Int { groups[group].session }
    mutating func group(of member: Int) -> Int? { processes[member].group }
    mutating func setGroup(_ group: Int?, of member: Int) { processes[member].group = group }
    mutating func firstProcess() -> Int? { all.first }
    mutating func process(after member: Int) -> Int? {
        let at = all.firstIndex(of: member)!
        return at + 1 < all.count ? all[at + 1] : nil
    }
    mutating func stage(of member: Int) -> ProcessStage { processes[member].stage }
    mutating func advance(_ member: Int, to stage: ProcessStage, _: inout Spinning) {
        precondition(stage.rawValue == processes[member].stage.rawValue + 1, "a stage is left out")
        processes[member].stage = stage
    }
    mutating func setEnded(_ member: Int, _ ended: Ended) { processes[member].ended = ended }
    mutating func ended(of member: Int) -> Ended? { processes[member].ended }
    mutating func childrensUsage(of member: Int) -> ResourceUsage { processes[member].childrensUsage }
    mutating func addChildrensUsage(_ usage: ResourceUsage, to member: Int) { processes[member].childrensUsage.add(usage) }
    mutating func forget(_ member: Int) { all.removeAll { $0 == member } }
    mutating func ignoresChildren(_ member: Int, _: inout Spinning) -> Bool { processes[member].ignoresChildren }
    mutating func endBorrowing(_ member: Int, _: inout Spinning) { processes[member].isBorrowing = false }
    mutating func isStoppedBySignal(_ member: Int, _: inout Spinning) -> Bool { processes[member].stopped != nil }
    mutating func takeStopReport(_ member: Int, consume: Bool, _: inout Spinning) -> Signal? {
        guard let signal = processes[member].stopped, !processes[member].isStopWaited else { return nil }
        if consume { processes[member].isStopWaited = true }
        return signal
    }
    mutating func takeContinuedReport(_ member: Int, consume: Bool, _: inout Spinning) -> Bool {
        let was = processes[member].isContinued
        if consume { processes[member].isContinued = false }
        return was
    }
    mutating func users(of member: Int, _: inout Spinning) -> (user: UInt32, group: UInt32, real: UInt32) {
        let user = processes[member].user
        return (user, user + 100, user)
    }
    mutating func groupSignals(of member: Int, _: inout Spinning) -> UInt64 { processes[member].groupSignals }
    mutating func countGroupSignal(_ member: Int, _: inout Spinning) { processes[member].groupSignals += 1 }
    mutating func refusal(of signal: Signal?, by caller: Int, to target: Int, _: inout Spinning) -> Errno? {
        let mine = processes[caller].user
        return mine == 0 || mine == processes[target].user ? nil : .EPERM
    }
    mutating func hidden(_ target: Int, from caller: Int, _: inout Spinning) -> Errno? { nil }
    mutating func hasExecuted(_ member: Int, _: inout Spinning) -> Bool { processes[member].hasExecuted }

    mutating func send(_ info: SignalInfo, to member: Int, _: inout Spinning) {
        sent.append(Sent(signal: info.signal.rawValue, to: member))
        if info.signal == .resume || info.signal == .kill { processes[member].stopped = nil }
    }
    mutating func moveChildSignal(_ child: Int, to next: Int, _: inout Spinning) {
        processes[child].recordOn = nil
    }
    mutating func withdrawChildSignal(_ child: Int, _: inout Spinning) { processes[child].recordOn = nil }
    mutating func tellOfExit(_ child: Int, _ code: SignalInfo.Code, status: Int32, _: inout Spinning) {
        guard let parent = processes[child].links.parent else { return }
        told.append(Sent(signal: processes[child].number, to: parent))
        if processes[parent].stage == .alive { processes[child].recordOn = parent }
    }
    mutating func wakeWaiters(of member: Int, _: inout Spinning) {}
}
