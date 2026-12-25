// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Core
import KernelFoundation
import Synchronization

// Uses and the ender, and what a thread owns (docs/lld/address-spaces.md, Uses).

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

private struct Counts: ~Copyable {
    let made = Atomic<UInt64>(0)
    /// Freed at once, since there was no memory for it: never used, and so never ended.
    let refused = Atomic<UInt64>(0)
    let ended = Atomic<UInt64>(0)
    let freed = Atomic<UInt64>(0)
    let failures = Atomic<UInt64>(0)
}
private let counts = Counts()

/// An object whose end sleeps, and must come once.
private struct Thing: ~Copyable, Used {
    let references = RefCount()
    let uses = UseCount()
    let isAtWork = SpinLock(true)

    deinit { counts.freed.wrappingAdd(1, ordering: .relaxed) }

    static func giveBackLast(_ object: consuming Ref<Thing>, _ context: inout Sleepable) {
        let isLast = object.object.isAtWork.withLock(&context) { isAtWork, spinning in
            if !object.object.uses.giveBack(&spinning) { return false }
            if !isAtWork { counts.failures.wrappingAdd(1, ordering: .relaxed) }
            isAtWork = false
            return true
        }
        if !isLast { return }
        sleepThread(until: platform.value.now() &+ platform.value.frequency / 100_000, &context)
        counts.ended.wrappingAdd(1, ordering: .relaxed)
    }
}

/// The one thing at a time that all of them know, and replace.
private struct Table: ~Copyable, Counted {
    let references = RefCount()
    let thing: SpinLock<Ref<Thing>>
    let seeds = Atomic<UInt64>(1)
    init(_ thing: consuming Ref<Thing>) { self.thing = SpinLock(thing) }

    /// A use of what is there, unless its last one has gone.
    func find(_ context: inout Sleepable) -> Use<Thing>? {
        let found = thing.withLock(&context) { thing, _ in thing.share() }
        return found.object.isAtWork.withLock(&context) { isAtWork, spinning in
            isAtWork ? Use(adding: found, &spinning) : nil
        }
    }

    /// The first use of a new one, which takes the place of one that has ended.
    func replace(_ context: inout Sleepable) -> Use<Thing> {
        let new = makeThing()
        let old = thing.withLock(&context) { thing, _ in
            let old = thing.share()
            thing = new.share()
            return old
        }
        _ = consume old
        return Use(new: new)
    }
}

private func makeThing() -> Ref<Thing> {
    while true {
        // Allocations may be made to fail.
        if let thing = Ref(Thing()) {
            counts.made.wrappingAdd(1, ordering: .relaxed)
            return thing
        }
        counts.refused.wrappingAdd(1, ordering: .relaxed)
    }
}

private enum User: ThreadBody {
    static func run(_ table: consuming Ref<Table>, _ context: inout Sleepable) {
        var random = table.object.seeds.wrappingAdd(0x9e37_79b9_7f4a_7c15, ordering: .relaxed).oldValue
        for _ in 0..<400 {
            random ^= random << 13
            random ^= random >> 7
            random ^= random << 17
            // Used like one that was found: so last uses are dropped also when the threads
            // happen to run one after the other.
            let use = table.object.find(&context) ?? table.object.replace(&context)
            let another = use.share()
            another.object.isAtWork.withLock(&context) { isAtWork, _ in
                if !isAtWork { counts.failures.wrappingAdd(1, ordering: .relaxed) }
            }
            // Dropped, or ended, in either order.
            if random & 1 == 0 { use.end(&context) } else { _ = consume use }
            if random & 2 == 0 { another.end(&context) } else { _ = consume another }
        }
    }
}

private func testUses(_ context: inout Sleepable) -> Bool {
    let dropped = droppedUses(&context)
    let first = makeThing()
    var table: Ref<Table>? = nil
    while table == nil { table = Ref(Table(first.share())) }
    let shared = table.take()!
    Use(new: first).end(&context)
    spawnAndJoin(shared, 6, &context)
    _ = consume shared
    finishDropped(&context)
    // The ender's own reference goes a moment before it counts, and so does the last user's.
    let made = counts.made.load(ordering: .relaxed)
    let refused = counts.refused.load(ordering: .relaxed)
    let isRight = counts.ended.load(ordering: .relaxed) == made && counts.freed.load(ordering: .relaxed) == made + refused
        && counts.failures.load(ordering: .relaxed) == 0
    if !isRight {
        log("    \(made) made, \(refused) refused, \(counts.ended.load(ordering: .relaxed)) ended, \(counts.freed.load(ordering: .relaxed)) freed")
    }
    let left = droppedUses(&context) - dropped
    log("    \(made) made so far, \(left) last uses dropped")
    return isRight && left > 0
}

private func spawnAndJoin(_ table: borrowing Ref<Table>, _ count: Int, _ context: inout Sleepable) {
    if count == 0 { return }
    while true {
        do throws(Errno) {
            let thread = try spawn(User.self, table.share(), ThreadName("use", count), priority: 120, &context)
            spawnAndJoin(table, count - 1, &context)
            return thread.join(&context)
        } catch {
            sleepThread(until: platform.value.now() &+ platform.value.frequency / 1000, &context)
        }
    }
}

private struct Own: ~Copyable { var number: Int; var use: Use<Thing>? }

private func testOwned(_ context: inout Sleepable) -> Bool {
    let before = counts.ended.load(ordering: .relaxed)
    let owned = ThreadOwned(Own(number: 1, use: Use(new: makeThing())))
    owned.adopt()
    owned.withValue { own in own.number += 1 }
    var own = owned.take()
    own.use.take()?.end(&context)
    return own.number == 2 && counts.ended.load(ordering: .relaxed) == before + 1
}

// Not inlined: its objects would make the frame larger under which all other tests run.
@inline(never) func testUsesAndOwners(_ context: inout Sleepable) {
    report("uses that are ended and dropped", testUses(&context))
    report("what a thread owns", testOwned(&context))
    failAllocations(7, every: true)
    report("uses with failing allocations", testUses(&context))
    failAllocations(0)
}
