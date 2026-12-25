// SPDX-License-Identifier: BSD-2-Clause
//
// What memory objects need of the checker's world. Every object, its slots and every frame
// are made in the setup closure, with `addObject`, which puts it in the middle of its life.
//
// The world also checks what must hold at every step:
//
// - An object whose last use has ended is not touched.
// - A frame is taken, put into an object, moved, taken out and freed in that order, each
//   once. Its record and its contents are plain variables, so a frame that is freed while
//   somebody reads it is a race or is found by what it reads.
// - A page is not taken out of its slot while somebody still reads it.
//
// The kernel's preconditions end the whole test process, so where a planted bug would reach
// one, the world fails the execution just before.
import Check
@testable import Core
import KernelFoundation

/// What a frame's record says.
public enum CheckedFrame: UInt64, Sendable { case free, taken, object, left, freed }

/// Pages of a model's object, at most.
public let checkedPages = 3
/// Frames that each thread may take.
private let framesPerThread = 3
private let threadLimit = 4
private let presetFrames = 6
private var frameCount: Int { threadLimit * framesPerThread + presetFrames }

final class ObjectParts {
    var cores: [UnsafeMutablePointer<ObjectCore<CheckedWorld>>] = []
    var uses: [Check.Atomic<UInt64>] = []
    var destroyed: [Ghost] = []
    var slots: [[Check.Plain<UInt64>]] = []
    var pages: [Check.Plain<UInt64>] = []
    var backing: [Check.Plain<UInt64>] = []
    var states: [Check.Plain<UInt64>] = []
    var contents: [Check.Plain<UInt64>] = []
    /// By thread: how many frames it has taken.
    var taken: [Ghost] = []
    /// Of the object that is being made: what its slots begin with.
    var next: [UInt64] = []
    var presetsUsed = 0
    /// Threads that have removed a page's mappings, and take it out next.
    var removing: Set<Int> = []
    /// Objects that a model makes as it runs, and how many are out.
    var spares: [ObjectRef] = []
    var sparesOut: Ghost?
    /// By object: counts the changes of its slots, for a model that waits without threads.
    var changes: [Check.Atomic<UInt64>] = []

    func drop() {
        for core in cores {
            core.deinitialize(count: 1)
            core.deallocate()
        }
        (cores, uses, destroyed, slots, pages, backing, states, contents, taken) = ([], [], [], [], [], [], [], [], [])
        (spares, sparesOut, changes) = ([], nil, [])
        removing = []
    }
}

/// The slots of one object: a plain word for each page.
public struct CheckedSlots: PageSlots, ~Copyable {
    unowned let world: CheckedWorld
    let words: [Check.Plain<UInt64>]
    let number: Int

    public borrowing func slot(_ page: UInt64) -> PageSlot {
        if page >= UInt64(words.count) { return .empty }
        let slot = PageSlot(rawValue: words[Int(page)].load())
        // Before `remove`, whose precondition would end the process.
        if world.objects!.removing.contains(world.model.currentThread()), case .leaving(_, let readers) = slot.state,
           readers != 0 {
            world.abandon("a page is taken out while it is read")
        }
        return slot
    }
    public borrowing func set(_ page: UInt64, _ slot: PageSlot) {
        if slot == .empty { world.objects!.removing.remove(world.model.currentThread()) }
        words[Int(page)].store(slot.rawValue)
        // For who waits without a thread to be woken.
        if world.exec == nil { _ = world.objects!.changes[number].wrappingAdd(1, ordering: .releasing) }
    }
    public borrowing func makePlace(_ page: UInt64) throws(Errno) {
        if page >= UInt64(words.count) { world.abandon("a model's object has no page \(page)") }
    }
    public borrowing func next(_ page: UInt64, before end: UInt64) -> UInt64? {
        var at = page
        while at < min(end, UInt64(words.count)) {
            if words[Int(at)].load() != 0 { return at }
            at += 1
        }
        return nil
    }
    public borrowing func trim(_ pages: Range<UInt64>) {}
    public static var together: UInt64 { 1 }
}

/// One use of an object. Dropping the last ends the object at once: the ender is "Uses".
public struct CheckedUse: ~Copyable {
    // Trivial, so that `discard` is allowed.
    fileprivate let world: Unmanaged<CheckedWorld>
    public let ref: ObjectRef

    fileprivate init(_ world: CheckedWorld, _ ref: ObjectRef) {
        self.world = .passUnretained(world)
        self.ref = ref
    }

    fileprivate consuming func leak() -> ObjectRef {
        let ref = ref
        discard self
        return ref
    }

    deinit {
        let world = world.takeUnretainedValue()
        if world.giveBackUnlessLast(ref) { return }
        var context = Sleepable()
        world.end(lastUseOf: ref, &context)
    }
}

extension CheckedWorld: ObjectWorld {
    public typealias Slots = CheckedSlots
    public typealias ObjectUse = CheckedUse

    // MARK: Making a model, in the setup closure

    /// After `makeExec`.
    public func makeObjects() {
        let parts = ObjectParts()
        objects = parts
        for number in 0..<frameCount {
            parts.states.append(model.plain("frame \(number)", 0) as Check.Plain<UInt64>)
            parts.contents.append(model.plain("contents \(number)", 0) as Check.Plain<UInt64>)
        }
        for _ in 0..<threadLimit { parts.taken.append(model.ghost()) }
        parts.sparesOut = model.ghost()
    }

    /// An object in the middle of its life. `uses` counts those of the model's threads and of
    /// the objects in front. `resident` are its pages with their contents.
    public func addObject(
        _ kind: ObjectKind, pages: UInt64, uses: Int, backing: ObjectRef = .none, offset: UInt64 = 0,
        resident: [Int: UInt64] = [:], isSoleView: Bool = false
    ) -> ObjectRef {
        let parts = objects!
        let number = parts.cores.count
        let ref = ObjectRef(UInt64(number + 1) * 2)
        parts.next = [UInt64](repeating: 0, count: checkedPages)
        for (page, contents) in resident.sorted(by: { $0.key < $1.key }) {
            let frame = threadLimit * framesPerThread + parts.presetsUsed
            parts.presetsUsed += 1
            var slot = PageSlot.empty
            slot.claim()
            slot.fill(UInt32(frame))
            _ = slot.endRead()
            parts.next[page] = slot.rawValue
            // The frame's words were made before.
            parts.states[frame] = model.plain("frame \(frame) of the setup", CheckedFrame.object.rawValue)
            parts.contents[frame] = model.plain("contents \(frame) of the setup", contents)
        }
        presets["sole view#\(number)"] = isSoleView ? 1 : 0
        presets["backing#\(number)"] = backing.rawValue
        presets["backing offset#\(number)"] = offset
        parts.uses.append(model.atomic("uses of object \(number)", UInt64(uses)))
        parts.destroyed.append(model.ghost())
        parts.changes.append(model.atomic("changes of object \(number)", 0))
        let place = UnsafeMutablePointer<ObjectCore<CheckedWorld>>.allocate(capacity: 1)
        place.initialize(to: ObjectCore(self, kind, pages: pages))
        parts.cores.append(place)
        return ref
    }

    private func index(_ object: ObjectRef) -> Int { Int(object.rawValue / 2) - 1 }

    public subscript(object: ObjectRef) -> ObjectCore<CheckedWorld> {
        @_unsafeSelfDependentResult borrow {
            if objects!.destroyed[index(object)].value != 0 { abandon("an object that has ended is touched") }
            return objects!.cores[index(object)].pointee
        }
    }

    public func makeSlots() -> CheckedSlots {
        let parts = objects!
        var words: [Check.Plain<UInt64>] = []
        for page in 0..<checkedPages { words.append(model.plain("slot \(page) of object \(parts.slots.count)", parts.next[page])) }
        parts.slots.append(words)
        return CheckedSlots(world: self, words: words, number: parts.slots.count - 1)
    }

    // MARK: Uses

    /// Another use of an object that the caller has one of.
    public func another(_ object: ObjectRef) -> CheckedUse {
        _ = objects!.uses[index(object)].wrappingAdd(1, ordering: .relaxed)
        return CheckedUse(self, object)
    }

    public func object(_ use: borrowing CheckedUse) -> ObjectRef { use.ref }
    public func share(_ use: borrowing CheckedUse) -> CheckedUse { another(use.ref) }
    public func keep(_ use: consuming CheckedUse) -> UInt64 { use.leak().rawValue }
    public func takeBack(_ word: UInt64) -> CheckedUse {
        // A walk that goes down a chain which is no longer there gets here.
        if word == 0 { abandon("a use of no object is taken back") }
        return CheckedUse(self, ObjectRef(word))
    }
    public func endUnlessLast(_ use: consuming CheckedUse) -> ObjectRef? {
        let ref = use.leak()
        return giveBackUnlessLast(ref) ? nil : ref
    }

    fileprivate func giveBackUnlessLast(_ object: ObjectRef) -> Bool {
        let uses = objects!.uses[index(object)]
        var old = uses.load(ordering: .relaxed)
        while old > 1 {
            let (exchanged, now) = uses.compareExchange(
                expected: old, desired: old - 1, successOrdering: .releasing, failureOrdering: .relaxed)
            if exchanged { return true }
            old = now
        }
        if old != 1 { abandon("a use is given back that was not counted") }
        return false
    }

    public func giveBackLastUse(_ object: ObjectRef, _: inout Spinning) -> Bool {
        let old = objects!.uses[index(object)].wrappingSubtract(1, ordering: .acquiringAndReleasing).oldValue
        if old == 0 { abandon("a use is given back that was not counted") }
        return old == 1
    }

    public func forget(_ object: ObjectRef) {
        var context = Sleepable()
        self[object].freePages(self, &context)
        objects!.destroyed[index(object)].store(1)
    }

    public func hasOneUse(_ object: ObjectRef, _: inout Spinning) -> Bool {
        objects!.uses[index(object)].load(ordering: .acquiring) == 1
    }

    /// An object for `makeObject` to hand out, in the setup closure.
    @discardableResult
    public func addSpareObject() -> ObjectRef {
        let ref = addObject(.anonymous, pages: UInt64(checkedPages), uses: 1)
        objects!.spares.append(ref)
        return ref
    }

    /// One of the spares. `ENOMEM` when there is none left.
    public func makeObject(pages: UInt64) throws(Errno) -> CheckedUse {
        let parts = objects!
        guard let out = parts.sparesOut, Int(out.load()) < parts.spares.count else { throw .ENOMEM }
        let ref = parts.spares[Int(out.load())]
        out.store(out.load() + 1)
        var context = Sleepable()
        self[ref].withLock(&context) { state, _ in state.setPages(pages) }
        return CheckedUse(self, ref)
    }

    public func sleep(
        on object: borrowing ObjectCore<CheckedWorld>, _ context: inout Sleepable,
        until isDone: (borrowing ObjectState<CheckedWorld>) -> Bool
    ) {
        if exec != nil { return sleepOnWaiters(of: object, &context, until: isDone) }
        // No scheduler: the thread waits for the next change of a slot, and looks again.
        let number = objects!.cores.indices.first { number in
            withUnsafePointer(to: object) { $0 == UnsafePointer(objects!.cores[number]) }
        }!
        while true {
            let before = objects!.changes[number].load(ordering: .acquiring)
            if object.withLock(&context, { state, _ in isDone(state) }) { return }
            objects!.changes[number].wait(ordering: .acquiring) { $0 != before }
        }
    }

    // MARK: Frames

    func change(_ frame: UInt32, _ from: CheckedFrame, _ to: CheckedFrame) {
        let state = objects!.states[Int(frame)]
        let found = state.load()
        if found != from.rawValue { abandon("frame \(frame) is \(CheckedFrame(rawValue: found)!), expected \(from)") }
        state.store(to.rawValue)
    }

    public func takeFrame() throws(Errno) -> UInt32 {
        let thread = model.currentThread()
        let taken = objects!.taken[thread].load()
        if taken >= UInt64(framesPerThread) { throw .ENOMEM }
        objects!.taken[thread].store(taken + 1)
        let frame = UInt32(thread * framesPerThread) + UInt32(taken)
        change(frame, .free, .taken)
        return frame
    }
    public func freeFrame(_ frame: UInt32) {
        if spaces != nil { expectUnused(frame) }
        change(frame, .taken, .freed)
        objects!.contents[Int(frame)].store(0xdead)
    }
    public func contents(_ frame: UInt32) -> UInt64 {
        expectTaken(frame)
        return objects!.contents[Int(frame)].load()
    }
    public func write(_ frame: UInt32, _ value: UInt64) {
        expectTaken(frame)
        objects!.contents[Int(frame)].store(value)
    }
    private func expectTaken(_ frame: UInt32) {
        // Without a step: whoever uses a frame does not read its record.
        let state = objects!.states[Int(frame)].value
        if state == CheckedFrame.free.rawValue || state == CheckedFrame.freed.rawValue {
            abandon("frame \(frame) is used, and is free")
        }
    }
    public func zero(_ frame: UInt32) { write(frame, 0) }
    public func copy(_ from: UInt32, to: UInt32) { write(to, contents(from)) }
    public func enter(_ frame: UInt32, _ object: ObjectRef, page: UInt64) { change(frame, .taken, .object) }
    public func move(_ frame: UInt32, to object: ObjectRef, page: UInt64) { change(frame, .object, .object) }
    public func leave(_ frame: UInt32) -> Bool {
        if spaces == nil {
            change(frame, .object, .taken)
            return true
        }
        // As the kernel's, under the list's lock: who clears a mapping holds the frame there.
        var context = Sleepable()
        return withMappingList(frame, &context) { _ in
            if mappings(frame).first != 0 { abandon("frame \(frame) leaves its object while it is mapped") }
            let isFree = spaces!.holds[Int(frame)].load() == 0
            change(frame, .object, isFree ? .taken : .left)
            return isFree
        }
    }
    public func removeMappings(_ frame: UInt32, _ context: inout Sleepable) {
        if spaces != nil {
            removeAllMappings(frame, &context)
        } else {
            model.step("remove the mappings of frame \(frame)")
        }
        objects!.removing.insert(model.currentThread())
    }

    // MARK: Looking, without a step

    public func peekSlot(_ object: ObjectRef, _ page: Int) -> PageSlot {
        PageSlot(rawValue: objects!.slots[index(object)][page].value)
    }
    public func peekFrame(_ frame: Int) -> CheckedFrame { CheckedFrame(rawValue: objects!.states[frame].value)! }
    public func peekContents(_ frame: Int) -> UInt64 { objects!.contents[frame].value }
    public func isEnded(_ object: ObjectRef) -> Bool { objects!.destroyed[index(object)].value != 0 }
    public func peekUses(_ object: ObjectRef) -> UInt64 { objects!.uses[index(object)].value }

    /// Nil when nobody has a claim, a read or a page that leaves, and every frame is in one
    /// slot or has been freed, or was never taken.
    public func objectsAreWrong() -> String? {
        let parts = objects!
        var found = [Int](repeating: 0, count: frameCount)
        for (number, words) in parts.slots.enumerated() {
            for (page, word) in words.enumerated() where word.value != 0 {
                if parts.destroyed[number].value != 0 { return "a page is left in an object that has ended" }
                guard case .resident(let frame, 0) = PageSlot(rawValue: word.value).state else {
                    return "page \(page) of object \(number) is left claimed, read or leaving"
                }
                found[Int(frame)] += 1
            }
        }
        for frame in 0..<frameCount {
            let state = peekFrame(frame)
            if state == .object && found[frame] != 1 { return "frame \(frame) is in \(found[frame]) slots" }
            if state != .object && found[frame] != 0 { return "frame \(frame) is in a slot, and is \(state)" }
            if state == .taken || state == .left { return "frame \(frame) is lost" }
        }
        return nil
    }
}
