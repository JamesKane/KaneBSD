// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation

/// The kernel's table of one mount's vnodes. Its chains go through the vnodes, so entering
/// one never needs memory. A new one goes to the front of its chain, so the numbers of the
/// entries fall along it, and a walk can go on after any change.
struct MountNames: VnodeNames, ~Copyable {
    typealias Threads = KernelWorld
    typealias Handle = Ref<Vnode>
    typealias User = Use<Vnode>

    private static var buckets: Int { 1024 }

    let waiters = WaitList()
    private var heads: Table<Ref<Vnode>?>
    private var entered: UInt64 = 0
    private var firstPutOff: Ref<Vnode>? = nil
    private var lastPutOff: Ref<Vnode>? = nil
    private(set) var putOffCount = 0
    var inProgress = 0
    var isRefusing = false
    /// The mount itself, from mounting to unmounting: its vnodes need a `Ref` to it.
    var mount: Ref<Mount>? = nil
    /// The directory that it is mounted on. Nil for the root filesystem.
    var covered: Use<Vnode>? = nil

    init() throws(Errno) {
        heads = try Self.emptyHeads()
    }

    private static func emptyHeads() throws(Errno) -> Table<Ref<Vnode>?> {
        var heads = try Table<Ref<Vnode>?>(capacity: buckets)
        for _ in 0..<buckets { try heads.append(nil) }
        return heads
    }

    private static func bucket(_ id: UInt64) -> Int { Int(truncatingIfNeeded: id) & (buckets - 1) }

    borrowing func find(_ id: UInt64, _ spinning: inout Spinning) -> Ref<Vnode>? {
        var at = heads[Self.bucket(id)].shared()
        while let vnode = at.take() {
            if vnode.object.id == id { return vnode }
            at = vnode.object.life.withLock(&spinning) { life, _ in life.next.shared() }
        }
        return nil
    }

    borrowing func next(_ cursor: inout TableCursor, _ spinning: inout Spinning) -> Ref<Vnode>? {
        while cursor.bucket < Self.buckets {
            var at = heads[cursor.bucket].shared()
            while let vnode = at.take() {
                let serial = vnode.object.life.withLock(&spinning) { life, _ in
                    at = life.next.shared()
                    return life.serial
                }
                if serial < cursor.before {
                    cursor.before = serial
                    return vnode
                }
            }
            cursor.bucket += 1
            cursor.before = .max
        }
        return nil
    }

    mutating func enter(_ vnode: borrowing Ref<Vnode>, _ spinning: inout Spinning) {
        entered += 1
        let bucket = Self.bucket(vnode.object.id)
        var old = exchange(&heads[bucket], with: vnode.share())
        let serial = entered
        vnode.object.life.withLock(&spinning) { life, _ in
            life.serial = serial
            let none = exchange(&life.next, with: old.take())
            _ = consume none
        }
    }

    // The caller has a reference, so none that is dropped here is the last.
    mutating func remove(_ vnode: borrowing Ref<Vnode>, _ spinning: inout Spinning) {
        var after = vnode.object.life.withLock(&spinning) { life, _ in life.next.take() }
        let bucket = Self.bucket(vnode.object.id)
        let wanted = vnode.address
        var at = heads[bucket].shared()
        if at.isOf(wanted) {
            let old = exchange(&heads[bucket], with: after.take())
            _ = consume old
            return
        }
        while let before = at.take() {
            let isFound = before.object.life.withLock(&spinning) { life, _ in
                if !life.next.isOf(wanted) {
                    at = life.next.shared()
                    return false
                }
                let old = exchange(&life.next, with: after.take())
                _ = consume old
                return true
            }
            if isFound { return }
        }
        panic("a vnode that is not in its table is removed")
    }

    borrowing func stage(of vnode: borrowing Ref<Vnode>, _ spinning: inout Spinning) -> Stage {
        vnode.object.life.withLock(&spinning) { life, _ in life.stage }
    }
    mutating func setStage(_ stage: Stage, of vnode: borrowing Ref<Vnode>, _ spinning: inout Spinning) {
        vnode.object.life.withLock(&spinning) { life, _ in life.stage = stage }
    }
    borrowing func isCondemned(_ vnode: borrowing Ref<Vnode>, _ spinning: inout Spinning) -> Bool {
        vnode.object.life.withLock(&spinning) { life, _ in life.isCondemned }
    }
    mutating func condemn(_ vnode: borrowing Ref<Vnode>, _ spinning: inout Spinning) {
        vnode.object.life.withLock(&spinning) { life, _ in life.isCondemned = true }
    }
    borrowing func isLastUseDue(_ vnode: borrowing Ref<Vnode>) -> Bool { vnode.object.needsLastUse }

    borrowing func uses(of vnode: borrowing Ref<Vnode>) -> UInt32 { vnode.object.uses.newest }
    mutating func addUse(of vnode: borrowing Ref<Vnode>, _ spinning: inout Spinning) -> Use<Vnode> {
        Use(adding: vnode, &spinning)
    }
    mutating func giveBackUnlessLast(of vnode: borrowing Ref<Vnode>, _ spinning: inout Spinning) -> Bool {
        vnode.object.uses.giveBackUnlessLast()
    }
    mutating func giveBackUse(of vnode: borrowing Ref<Vnode>, _ spinning: inout Spinning) -> Bool {
        vnode.object.uses.giveBack(&spinning)
    }

    mutating func putOff(_ vnode: borrowing Ref<Vnode>, _ spinning: inout Spinning) {
        var new: Ref<Vnode>? = vnode.share()
        switch lastPutOff {
        case .some(let last):
            last.object.life.withLock(&spinning) { life, _ in
                let none = exchange(&life.nextPutOff, with: new.take())
                _ = consume none
            }
        case .none:
            let none = exchange(&firstPutOff, with: new.take())
            _ = consume none
        }
        let old = exchange(&lastPutOff, with: vnode.share())
        _ = consume old
        putOffCount += 1
    }

    mutating func takePutOff(_ spinning: inout Spinning) -> Ref<Vnode>? {
        guard let first = firstPutOff.take() else { return nil }
        var next = first.object.life.withLock(&spinning) { life, _ in life.nextPutOff.take() }
        if lastPutOff.isOf(first.address) { lastPutOff = nil }
        let none = exchange(&firstPutOff, with: next.take())
        _ = consume none
        putOffCount -= 1
        return first
    }
}

extension Optional where Wrapped == Ref<Vnode> {
    /// Another reference to the same.
    borrowing func shared() -> Ref<Vnode>? {
        switch self {
        case .some(let vnode): return vnode.share()
        case .none: return nil
        }
    }
    borrowing func isOf(_ address: UInt) -> Bool {
        switch self {
        case .some(let vnode): return vnode.address == address
        case .none: return false
        }
    }
}
