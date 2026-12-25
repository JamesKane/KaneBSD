// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Core
import KernelFoundation
import Security
import Synchronization
import Vfs

// What the file layer is built on (docs/lld/vnode-layer.md): locks that several objects share
// and that change while they are used, values without their types, and open files. Vnodes
// themselves are tested with the test filesystem.

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

private struct Counts: ~Copyable {
    let made = Atomic<Int>(0)
    let ended = Atomic<Int>(0)
    let closed = Atomic<Int>(0)
    let failures = Atomic<Int>(0)
    let joined = Atomic<Int>(0)
    let left = Atomic<Int>(0)
    let bytes = Atomic<Int>(0)
}
private let counts = Counts()

private func expect(_ isRight: Bool) { if !isRight { counts.failures.wrappingAdd(1, ordering: .relaxed) } }

/// Two numbers that only a holder of the lock may see differ.
private struct Pair: ~Copyable {
    var first: UInt64 = 0
    var second: UInt64 = 0
    init() { counts.made.wrappingAdd(1, ordering: .relaxed) }
    deinit { counts.ended.wrappingAdd(1, ordering: .relaxed) }
}
private enum Pairs: ContentKind { typealias Content = Pair }

private struct Thing: GroupLocked, ~Copyable {
    let references = RefCount()
    let guarded: Guarded
    /// What `willUnlock` saw last.
    let last = Atomic<UInt64>(0)

    init() throws(Errno) { guarded = Guarded(try Erased(Pair()), try newLock()) }

    static func willUnlock(_ held: borrowing Held<Thing, UnknownContent>) {
        if held.isEmpty { return }
        let now = held.with(Pairs.self) { pair in pair.content.first }
        held.object.last.store(now, ordering: .relaxed)
    }
}

private func newLock() throws(Errno) -> Ref<GroupLock> {
    guard let lock = Ref(GroupLock(reason: "group", order: .vnode)) else { throw .ENOMEM }
    return lock
}
private func newThing() throws(Errno) -> Ref<Thing> {
    guard let thing = Ref(try Thing()) else { throw .ENOMEM }
    return thing
}

private struct Things: Counted, ~Copyable {
    let references = RefCount()
    let parent: Ref<Thing>
    let one: Ref<Thing>
    let two: Ref<Thing>
    let seeds = Atomic<UInt64>(1)
    let changes = Atomic<UInt64>(0)

    init(_ parent: consuming Ref<Thing>, _ one: consuming Ref<Thing>, _ two: consuming Ref<Thing>) {
        self.parent = parent
        self.one = one
        self.two = two
    }
}

private var workerCount: Int { 6 }
private var roundCount: Int { 400 }

private func change(_ held: inout Held<Thing, UnknownContent>) {
    held.withChange(Pairs.self) { pair in
        expect(pair.content.first == pair.content.second)
        pair.content.first += 1
        for _ in 0..<20 { processor_pause() }
        pair.content.second += 1
    }
}

private enum Worker: ThreadBody {
    static func run(_ things: consuming Ref<Things>, _ context: inout Sleepable) {
        var random = things.object.seeds.wrappingAdd(0x9e37_79b9_7f4a_7c15, ordering: .relaxed).oldValue
        var changes: UInt64 = 0
        for _ in 0..<roundCount {
            random ^= random << 13
            random ^= random >> 7
            random ^= random << 17
            if random & 8 == 0 {
                changes += step(things.object.parent.object, things.object.one.object, random, &context)
            } else {
                changes += step(things.object.parent.object, things.object.two.object, random, &context)
            }
        }
        things.object.changes.wrappingAdd(changes, ordering: .relaxed)
    }

    /// Returns how many changes it made.
    static func step(_ parent: borrowing Thing, _ child: borrowing Thing, _ random: UInt64, _ context: inout Sleepable) -> UInt64 {
        switch random & 7 {
        case 0, 1, 2:
            child.withShared(&context) { held, _ in
                held.with(Pairs.self) { pair in expect(pair.content.first == pair.content.second) }
            }
            return 0
        case 3, 4:
            child.withExclusive(&context) { held, _ in change(&held) }
            return 1
        case 5:
            // The child gets the parent's lock, if it is free and has another.
            return parent.withExclusive(&context) { parent, context in
                change(&parent)
                if parent.covers(child, &context) { return 1 }
                let isJoined = child.tryExclusive(&context) { child, context in
                    child.join(parent, &context)
                    change(&child)
                    return true
                }
                if isJoined != true { return 1 }
                counts.joined.wrappingAdd(1, ordering: .relaxed)
                return 2
            }
        default:
            // Without memory it keeps the lock that it has.
            let lock: Ref<GroupLock>
            do throws(Errno) { lock = try newLock() } catch { return 0 }
            var new: Ref<GroupLock>? = lock
            child.withExclusive(&context) { child, context in
                child.leave(for: new.take()!, &context)
                change(&child)
            }
            counts.left.wrappingAdd(1, ordering: .relaxed)
            return 1
        }
    }
}

private func spawnAndJoin(_ things: borrowing Ref<Things>, _ count: Int, _ context: inout Sleepable) throws(Errno) {
    if count == 0 { return }
    let thread = try spawn(Worker.self, things.share(), ThreadName("group", count), priority: 120, &context)
    do throws(Errno) { try spawnAndJoin(things, count - 1, &context) } catch {
        thread.join(&context)
        throw error
    }
    thread.join(&context)
}

private func total(_ thing: borrowing Thing, _ context: inout Sleepable) -> UInt64 {
    thing.withShared(&context) { held, _ in
        held.with(Pairs.self) { pair in
            expect(pair.content.first == pair.content.second && thing.last.load(ordering: .relaxed) == pair.content.first)
            return pair.content.first
        }
    }
}

private func testTwo(_ one: borrowing Thing, _ two: borrowing Thing, _ context: inout Sleepable) throws(Errno) {
    var lock: Ref<GroupLock>? = try newLock()
    one.withExclusive(&context) { held, context in held.leave(for: lock.take()!, &context) }
    let isDone = one.withExclusive(&context) { one, context in
        let isDone = two.tryExclusive(&context) { two, _ in
            var set = HeldSet(&one)
            set.add(&two)
            set.with(0, 1) { first, second in
                change(&first)
                change(&second)
            }
            return true
        }
        expect(one.takeContent() != nil)
        expect(one.isEmpty && one.takeContent() == nil)
        return isDone == true
    }
    expect(isDone)
}

private func testGroupLocks(_ context: inout Sleepable) -> Bool {
    let failures = counts.failures.load(ordering: .relaxed)
    do throws(Errno) {
        guard let things = Ref(Things(try newThing(), try newThing(), try newThing())) else { throw .ENOMEM }
        try spawnAndJoin(things, workerCount, &context)
        let seen = total(things.object.parent.object, &context) + total(things.object.one.object, &context)
            + total(things.object.two.object, &context)
        expect(seen == things.object.changes.load(ordering: .relaxed))
        // Two held at once, by number; and one that dies.
        try testTwo(things.object.one.object, things.object.two.object, &context)
        log("    \(seen) changes, \(counts.joined.load(ordering: .relaxed)) locks joined, \(counts.left.load(ordering: .relaxed)) left")
    } catch {
        return false
    }
    let made = counts.made.load(ordering: .relaxed), ended = counts.ended.load(ordering: .relaxed)
    return counts.failures.load(ordering: .relaxed) == failures && made == ended
        && counts.joined.load(ordering: .relaxed) > 0 && counts.left.load(ordering: .relaxed) > 0
}

// MARK: Values and functions without their types

/// As aligned as Swift allows.
private struct Wide: ~Copyable {
    @_alignment(16) struct Line { var words = InlineArray<8, UInt64>(repeating: 3) }
    var line = Line()
}

private func testErased(_ context: inout Sleepable) -> Bool {
    let failures = counts.failures.load(ordering: .relaxed), made = counts.made.load(ordering: .relaxed)
    let ended = counts.ended.load(ordering: .relaxed)
    func isEnded(_ count: Int) -> Bool { counts.ended.load(ordering: .relaxed) == ended + count }
    do throws(Errno) {
        var value = try Erased(Pair())
        expect(value.holds(Pair.self) && !value.holds(Wide.self) && isEnded(0))
        value[as: Pair.self].second += 1
        let pair = value.take(as: Pair.self)
        expect(pair.first == 0 && pair.second == 1 && isEnded(0))
        _ = consume pair
        expect(isEnded(1))
        _ = try Erased(Pair())
        expect(isEnded(2))
        let wide = try Erased(Wide())
        var sum: UInt64 = 0
        for index in 0..<8 { sum += wide[as: Wide.self].line.words[index] }
        expect(sum == 24)
    } catch {
        return false
    }
    let double = Method<UInt64, UInt64, Void, UInt64, Errno> { (number, more, _, _) throws(Errno) in
        if number == 0 { throw .EINVAL }
        more += 1
        return number * 2
    }
    let add = ChangingMethod<UInt64, UInt64, Void, Void, Never> { number, more, _, _ in number += more }
    let look = LookMethod<UInt64, UInt64, Bool, Never> { number, other in number == other }
    var number: UInt64 = 4, more: UInt64 = 1, nothing: Void = ()
    do throws(Errno) {
        expect(try double(number, &more, &nothing, &context) == 8 && more == 2)
        add(&number, &more, &nothing, &context)
        expect(look(number, 6) && !look(number, 7))
        _ = try double(0, &more, &nothing, &context)
        expect(false)
    } catch {
        expect(error == .EINVAL)
    }
    return counts.failures.load(ordering: .relaxed) == failures && counts.made.load(ordering: .relaxed) == made + 2
}

// MARK: Open files

/// A file whose byte at an offset is the offset.
private struct Numbers: FileBody, ~Copyable {
    static var kind: FileKind { .device }
    var hasOffset: Bool { true }
    let size: UInt64

    borrowing func read(_ data: inout DataMover, _ transfer: inout Transfer, _ context: inout Sleepable) throws(Failure) {
        while transfer.offset < size {
            let byte = InlineArray<1, UInt8>(repeating: UInt8(truncatingIfNeeded: transfer.offset))
            if data.take(byte.span.bytes) == 0 { return }
            transfer.offset += 1
        }
    }
    borrowing func status(_ context: inout Sleepable) throws(Failure) -> FileStatus {
        FileStatus(.characterDevice, mode: 0o444, links: 1, owner: 0, group: 0, id: 1, volume: 0, size: size, blocks: 0,
                   blockSize: 512)
    }
    consuming func close(_ context: inout Sleepable) { counts.closed.wrappingAdd(1, ordering: .relaxed) }
}

private struct Reading: Counted, ~Copyable {
    let references = RefCount()
    let file: Use<File>
    init(_ file: consuming Use<File>) { self.file = file }
}

private enum Reader: ThreadBody {
    static func run(_ reading: consuming Ref<Reading>, _ context: inout Sleepable) {
        var isAtEnd = false
        while !isAtEnd {
            isAtEnd = reading.object.file.object.position.withOffset(&context) { offset, context in
                var bytes = InlineArray<16, UInt8>(repeating: 0xff)
                var transfer = Transfer(offset: offset, mode: .read, sizeLimit: .max)
                let start = offset
                var span = bytes.mutableSpan
                var raw = span.mutableBytes
                var data = DataMover(&raw)
                do throws(Failure) { try reading.object.file.read(&data, &transfer, &context) } catch { expect(false) }
                let moved = data.moved
                offset = transfer.offset
                expect(offset == start + UInt64(moved))
                counts.bytes.wrappingAdd(moved, ordering: .relaxed)
                // So that the other one comes meanwhile, and waits.
                sleepThread(until: platform.value.now() &+ platform.value.frequency / 100_000, &context)
                return moved == 0
            }
        }
    }
}

private func testOpenFiles(_ context: inout Sleepable) -> Bool {
    let failures = counts.failures.load(ordering: .relaxed), closed = counts.closed.load(ordering: .relaxed)
    counts.bytes.store(0, ordering: .relaxed)
    do throws(Errno) {
        let file = try File.open(Numbers(size: 1000), .read | .append)
        file.object.setMode(.write | .doNotWait)
        expect(file.object.mode == .read | .doNotWait)
        expect(refusal { () throws(Failure) in
            var bytes = InlineArray<4, UInt8>(repeating: 0)
            var elements = bytes.mutableSpan
            var raw = elements.mutableBytes
            var data = DataMover(&raw)
            var transfer = Transfer(offset: 0, mode: .none, sizeLimit: .max)
            try file.write(&data, &transfer, &context)
        } == .errno(.EBADF))
        expect(refusal { () throws(Failure) in
            expect(try file.status(&context).size == 1000)
            var bytes = InlineArray<4, UInt8>(repeating: 0)
            var elements = bytes.mutableSpan
            var raw = elements.mutableBytes
            try file.control(ControlCode(1), &raw, &context)
        } == .errno(.ENOTTY))
        guard let reading = Ref(Reading(file)) else { throw .ENOMEM }
        let first = try spawn(Reader.self, reading.share(), "read 1", priority: 120, &context)
        let second = try spawn(Reader.self, reading.share(), "read 2", priority: 120, &context)
        first.join(&context)
        second.join(&context)
        expect(counts.closed.load(ordering: .relaxed) == closed)
    } catch {
        return false
    }
    finishDropped(&context)
    return counts.failures.load(ordering: .relaxed) == failures && counts.bytes.load(ordering: .relaxed) == 1000
        && counts.closed.load(ordering: .relaxed) == closed + 1
}

private func refusal(_ body: () throws(Failure) -> Void) -> Failure? {
    do throws(Failure) { try body() } catch { return error }
    return nil
}

// MARK: A filesystem's functions

/// It has only what every filesystem must.
private enum EmptyFilesystem: FileSystem {
    struct Volume: ~Copyable {
        let number: UInt64
        deinit { counts.closed.wrappingAdd(1, ordering: .relaxed) }
    }
    struct Node: ~Copyable {}
    typealias Content = Node

    static var name: StaticString { "empty" }
    static func lookup(_ directory: borrowing Locked<Self>, _ name: Name, _: inout Sleepable) throws(Refusal) -> UInt64 {
        throw .errno(.ENOENT)
    }
    static func attributes(_ file: borrowing Locked<Self>) -> FileAttributes {
        FileAttributes(owner: 0, group: 0, mode: 0o555, isDirectory: true)
    }
    static func status(_ file: borrowing Locked<Self>, _: inout Sleepable) throws(Refusal) -> FileStatus {
        FileStatus(.directory, mode: 0o555, links: 2, owner: 0, group: 0, id: file.vnode.id, volume: file.volume.number, size: 0,
                   blocks: 0, blockSize: 512)
    }
    static func readDirectory(_ directory: borrowing Locked<Self>, from cookie: UInt64, _ entries: inout DirectoryEntries,
                              _: inout Sleepable) throws(Refusal) -> Bool { true }
    static func read(_ file: borrowing Locked<Self>, at: UInt64, _ data: inout DataMover, _: inout Sleepable) throws(Refusal) {
        throw .errno(.EISDIR)
    }
    static func node(_ mount: borrowing Mount, _ volume: borrowing Volume, _ id: UInt64, _: inout Sleepable)
        throws(Refusal) -> NewVnode<Node> { NewVnode(.directory, Node()) }
    static func root(_ volume: borrowing Volume) -> UInt64 { volume.number }
    static func statistics(_ volume: borrowing Volume, _: inout Sleepable) throws(Refusal) -> VolumeStatistics {
        VolumeStatistics(blockSize: 512, transferSize: 512, blocks: 0, free: 0, available: 0, nodes: 1, freeNodes: 0)
    }
    static func unmount(_ volume: borrowing Volume, _: inout Sleepable) {}
}

private func testMounts(_ context: inout Sleepable) -> Bool {
    let closed = counts.closed.load(ordering: .relaxed)
    do throws(Errno) {
        guard let type = Ref(FileSystemType(EmptyFilesystem.self)) else { return false }
        let mount = try Mount(EmptyFilesystem.self, type.share(), EmptyFilesystem.Volume(number: 7), number: 1)
        if mount[volumeOf: EmptyFilesystem.self].number != 7 { return false }
        _ = consume mount
    } catch {
        return false
    }
    return counts.closed.load(ordering: .relaxed) == closed + 1
}

/// Not inlined, as `testUsesAndOwners`.
@inline(never) func testFiles(_ context: inout Sleepable) {
    report("values and functions without their types", testErased(&context))
    report("locks that objects share", testGroupLocks(&context))
    report("open files", testOpenFiles(&context))
    report("a mount without its types", testMounts(&context))
}
