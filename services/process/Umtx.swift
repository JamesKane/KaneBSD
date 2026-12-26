// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Synchronization

// The plain wait and wake of `_umtx_op` (sys/kern/kern_umtx.c). Its locks come later
// (docs/lld/process-lifecycle.md, What is left out).

/// What a word is to those that wait on it: an address in a space, or for shared memory a
/// byte of an object.
public struct UmtxKey: Equatable, BitwiseCopyable {
    var holder: UInt64
    var offset: UInt64
    var isObject: Bool
}

/// One thread that waits. Its own wait list, so that a wake wakes it and no other.
private struct Waiter: Counted, ~Copyable {
    struct Place: ~Copyable {
        var isWoken = false
        var next: Ref<Waiter>? = nil
    }
    let references = RefCount()
    let key: UmtxKey
    let list = GuardedWaitList<Queue>()
    let place = GuardedCell<Place, Queue>(Place(), key: Queue.key)
}

/// All who wait, oldest first.
private struct Queue: CellGuard, ~Copyable {
    static var key: UInt64 { 0 }
    var cellKey: UInt64 { Self.key }
    var first: Ref<Waiter>? = nil

    mutating func append(_ waiter: consuming Ref<Waiter>) {
        var at = first?.share()
        while let one = at {
            let next = one.object.place.withValue(&self) { $0.next?.share() }
            if next == nil {
                var new: Ref<Waiter>? = waiter
                one.object.place.withValue(&self) { $0.next = new.take() }
                return
            }
            at = consume next
        }
        first = consume waiter
    }

    /// Takes off the oldest of `key` that `address` says, or with 0 the oldest of `key`. Nil:
    /// there is none.
    mutating func take(_ key: UmtxKey, _ address: UInt) -> Ref<Waiter>? {
        var before: Ref<Waiter>? = nil
        var at = first?.share()
        while let one = at {
            let next = one.object.place.withValue(&self) { $0.next?.share() }
            if one.object.key != key || (address != 0 && one.address != address) {
                before = consume one
                at = consume next
                continue
            }
            var rest: Ref<Waiter>? = nil
            one.object.place.withValue(&self) { rest = $0.next.take() }
            if let before = before.take() {
                before.object.place.withValue(&self) { $0.next = rest.take() }
            } else {
                first = rest.take()
            }
            return consume one
        }
        return nil
    }
}

private struct Queues: ~Copyable {
    let queue = SpinLock(Queue(), rank: .object)
}

private let queues = Late<Queues>()

/// Made by whoever waits or wakes first.
private func startQueues() throws(Errno) {
    if queues.isStarted { return }
    do throws(Errno) {
        try queues.start(Queues())
    } catch {
        if error != .EBUSY { throw error }
    }
}

extension Caller {
    /// The key of the word at `address`. With `isPrivate`, the program says that only its own
    /// threads wait there. Else it is looked up: `EFAULT` for what cannot be written. The key
    /// of shared memory means its object as long as the caller keeps `object`.
    public borrowing func umtxKey(
        _ address: UInt64, isPrivate: Bool, _ object: inout Use<MemoryObject>?, _ context: inout Sleepable
    ) throws(Errno) -> UmtxKey {
        if !isPrivate, let shared = try space.object.sharedPlace(of: address, &object, &context) {
            return UmtxKey(holder: shared.object.rawValue, offset: shared.offset, isObject: true)
        }
        return UmtxKey(holder: UInt64(space.objectAddress), offset: address, isObject: false)
    }
}

/// Waits until `wakeWord` on `key` wakes the caller, unless `holds` says at once that the
/// word has not the value. It is asked after the caller is queued, so that no wake is lost.
/// `ETIMEDOUT` at `deadline`, `interrupted`, `ENOMEM`, and what `holds` throws.
@inline(never) public func waitOnWord(
    _ key: UmtxKey, deadline: UInt64?, _ context: inout Sleepable,
    _ holds: (inout Sleepable) throws(Errno) -> Bool
) throws(Failure) {
    do throws(Errno) { try startQueues() } catch { throw .errno(error) }
    guard let waiter = Ref(Waiter(key: key)) else { throw .errno(.ENOMEM) }
    var mine: Ref<Waiter>? = waiter.share()
    queues.value.queue.withLock(&context) { queue, _ in queue.append(mine.take()!) }
    var failure: Failure? = nil
    do throws(Errno) {
        if try holds(&context) {
            do throws(WaitEnd) {
                let _: Bool = try queues.value.queue.wait(
                    on: waiter.object.list, &context, reason: "uwait", deadline: deadline, endsFor: .signals
                ) { queue, _ -> Bool? in waiter.object.place.withValue(&queue) { $0.isWoken } ? true : nil }
            } catch {
                switch error {
                case .timedOut: failure = .errno(.ETIMEDOUT)
                case .interrupted(let restart): failure = .interrupted(restart: restart)
                }
            }
        }
    } catch {
        failure = .errno(error)
    }
    var left: Ref<Waiter>? = nil
    let wasWoken = queues.value.queue.withLock(&context) { queue, _ in
        if waiter.object.place.withValue(&queue, { $0.isWoken }) { return true }
        left = queue.take(key, waiter.address)
        return false
    }
    _ = consume left
    // A wake that has come is not lost to a signal or a time.
    if !wasWoken, let failure { throw failure }
}

/// Wakes the oldest `count` that wait on `key`, and one if `count` is not above 0, as stock.
/// Nothing is done when nobody has ever waited.
public func wakeWord(_ key: UmtxKey, count: Int32, _ context: inout Sleepable) {
    if !queues.isStarted { return }
    var left = max(count, 1)
    while left > 0 {
        var taken: Ref<Waiter>? = nil
        queues.value.queue.withLock(&context) { queue, spinning in
            guard let waiter = queue.take(key, 0) else { return }
            waiter.object.place.withValue(&queue) { $0.isWoken = true }
            waiter.object.list.wakeAll(&queue, &spinning)
            taken = consume waiter
        }
        // The last reference may be this one, so it ends after the lock.
        guard let ended = taken.take() else { return }
        _ = consume ended
        left -= 1
    }
}
