// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Testing
@testable import Signals

private func signal(_ number: Int32) -> Signal { Signal(number)! }

@Test func numbers() {
    #expect(Signal(0) == nil && Signal(129) == nil && Signal(-1) == nil && Signal(.max) == nil)
    #expect(Signal(1) == .hangup && Signal(128)?.rawValue == 128)
}

/// Stock's `sigproptbl`, written down once more from its lists.
@Test func defaultActions() {
    let cores: Set<Int32> = [3, 4, 5, 6, 7, 8, 10, 11, 12]
    let stops: Set<Int32> = [17, 18, 21, 22]
    let ignored: Set<Int32> = [16, 20, 23, 28, 29]
    for number in 1...Signal.last {
        let expected: Signal.DefaultAction =
            cores.contains(number) ? .endWithCore : stops.contains(number) ? .stop
            : ignored.contains(number) ? .ignore : number == 19 ? .resume : .end
        #expect(signal(number).defaultAction == expected, "signal \(number)")
        #expect(signal(number).isTerminalStop == (stops.contains(number) && number != 17), "signal \(number)")
        #expect(signal(number).cannotBeCaught == (number == 9 || number == 17), "signal \(number)")
    }
}

@Test func setsAgainstSwifts() {
    var random = SystemRandomNumberGenerator()
    for _ in 0..<2000 {
        var one = SignalSet.none, other = SignalSet.none
        var model: Set<Int32> = [], second: Set<Int32> = []
        for _ in 0..<Int.random(in: 0..<40, using: &random) {
            let number = Int32.random(in: 1...128, using: &random)
            switch Int.random(in: 0..<4, using: &random) {
            case 0: one.remove(signal(number)); model.remove(number)
            case 1: other.insert(signal(number)); second.insert(number)
            default: one.insert(signal(number)); model.insert(number)
            }
        }
        func same(_ set: SignalSet, _ wanted: Set<Int32>) -> Bool {
            (1...128).allSatisfy { set.contains(signal($0)) == wanted.contains($0) }
                && set.isEmpty == wanted.isEmpty && set.first?.rawValue == wanted.min()
        }
        #expect(same(one, model) && same(other, second))
        #expect(same(one | other, model.union(second)))
        #expect(same(one & other, model.intersection(second)))
        #expect(same(one.subtracting(other), model.subtracting(second)))
        #expect(same(one.asMask, model.subtracting([9, 17])))
    }
    #expect(SignalSet.all.asMask.subtracting(SignalSet.all).isEmpty)
    // `sigset_t` is four words of 32 bits: signal 33 is the lowest bit of the second.
    #expect(SignalSet(signal(33)) == SignalSet(low: 1 << 32) && SignalSet(signal(65)) == SignalSet(high: 1))
    #expect(MemoryLayout<SignalSet>.size == 16)
}

@Test func whatStockKeepsOfAnAction() throws {
    let all = SignalAction(handler: 0x1000, flags: .all, mask: .all)
    let child = try all.checked(for: .child)
    #expect(child.flags == .all && child.mask == SignalSet.all.asMask && child.handler == 0x1000)
    #expect(try all.checked(for: .user1).flags == .onStack | .restart | .resetHandler | .noDefer | .information)
    // A flag that does not exist is refused only with a handler.
    let odd = SignalFlags(rawValue: 0x82)
    #expect(throws: Errno.EINVAL) { try SignalAction(handler: 2, flags: odd).checked(for: .user1) }
    #expect(try SignalAction(handler: 1, flags: odd).checked(for: .user1).flags == .restart)
    #expect(try SignalAction(flags: .information | .onStack).checked(for: .user1).flags == .onStack)
    for signal in [Signal.kill, .stop] {
        #expect(throws: Errno.EINVAL) { try SignalAction(handler: 1).checked(for: signal) }
        #expect(throws: Errno.EINVAL) { try SignalAction(handler: 0x1000).checked(for: signal) }
        #expect(try SignalAction().checked(for: signal) == SignalAction())
    }
}

/// One after another: they share the heap.
@Suite(.serialized) struct Actions {
    @Test func actionsAreCopied() throws {
        var parent = try SignalActions()
        for number in 1...Signal.last {
            let action = parent[signal(number)]
            #expect(action == SignalAction())
            parent[signal(number)] = SignalAction(handler: UInt64(number) + 1)
        }
        let child = try parent.copy()
        parent[.user1] = SignalAction()
        for number in 1...Signal.last {
            let handler = child[signal(number)].handler
            #expect(handler == UInt64(number) + 1)
        }
        let own = parent[.user1]
        #expect(own.isDefault)
    }

    @Test func withoutMemory() throws {
        let before = Heap.live
        defer { Heap.left = -1 }
        do {
            let parent = try SignalActions()
            let needed = Heap.live - before
            #expect(needed > 0)
            for left in 0..<needed {
                Heap.left = left
                #expect(throws: Errno.ENOMEM) { _ = try SignalActions() }
                Heap.left = left
                #expect(throws: Errno.ENOMEM) { _ = try parent.copy() }
                #expect(Heap.live == before + needed)
            }
            Heap.left = -1
            let first = parent[.hangup]
            #expect(first.isDefault)
        }
        #expect(Heap.live == before)
    }
}
