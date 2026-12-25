// SPDX-License-Identifier: BSD-2-Clause
import Dispatch
import Synchronization
import Testing
@testable import KernelFoundation

private struct Gate: CellGuard, ~Copyable {
    let cellKey: UInt64
    var first: Ref<Node>?
    init(_ key: UInt64) { cellKey = key }
}

private struct Node: Numbered, ~Copyable {
    let references = RefCount()
    let serial: UInt64
    let links: GuardedCell<Int, Gate>
    init(_ serial: UInt64, key: UInt64) {
        self.serial = serial
        links = GuardedCell(0, key: key)
    }
}

@Suite struct GuardedTests {
    @Test func aCellUnderItsLock() {
        let lock = SpinLock(Gate(7))
        let cell = GuardedCell<Int, Gate>(0, key: 7)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in
            var context = Sleepable()
            for _ in 0..<50_000 {
                lock.withLock(&context) { gate, _ in cell.withValue(&gate) { $0 += 1 } }
            }
        }
        var context = Sleepable()
        let sum = lock.withLock(&context) { gate, _ in cell.withValue(&gate) { $0 } }
        #expect(sum == 400_000)
    }

    /// Whoever holds the first lock hands the cell to the second, and back.
    @Test func aCellThatChangesItsLock() {
        let locks = InlineArray<2, SpinLock<Gate>> { SpinLock(Gate(UInt64($0) + 1)) }
        let cell = GuardedCell<Int, Gate>(0, key: 1)
        let turn = Atomic<Int>(0)
        DispatchQueue.concurrentPerform(iterations: 2) { me in
            var context = Sleepable()
            for round in 0..<20_000 {
                // Relaxed: the cell's own key must order what is in it.
                while turn.load(ordering: .relaxed) != round * 2 + me {}
                locks[me].withLock(&context) { gate, _ in
                    cell.withValue(&gate) { $0 += 1 }
                    cell.pass(&gate, to: UInt64(2 - me))
                }
                turn.store(round * 2 + me + 1, ordering: .relaxed)
            }
        }
        var gate = Gate(1)
        #expect(cell.withValue(&gate) { $0 } == 40_000)
    }

    @Test func aName() {
        var gate = Gate(1)
        let node = Ref(Node(5, key: 1))!
        let name = GuardedRef<Node, Gate>(node, &gate)
        let again = GuardedRef<Node, Gate>(node, &gate)
        #expect(name == again && name.serial == 5)
        name.withObject(&gate) { node, gate in node.links.withValue(&gate) { $0 = 3 } }
        let value = node.object.links.withValue(&gate) { $0 }
        #expect(value == 3 && node.object.references.value == 1)
        do {
            let mine = name.reference(&gate)
            #expect(mine.address == node.address && node.object.references.value == 2)
        }
        #expect(node.object.references.value == 1)
    }

    @Test func anothersLock() async {
        await #expect(processExitsWith: .failure) {
            let cell = GuardedCell<Int, Gate>(0, key: 1)
            var other = Gate(2)
            cell.withValue(&other) { $0 += 1 }
        }
        await #expect(processExitsWith: .failure) {
            let cell = GuardedCell<Int, Gate>(0, key: 1)
            var gate = Gate(1)
            cell.pass(&gate, to: 2)
            cell.withValue(&gate) { $0 += 1 }
        }
    }
}
