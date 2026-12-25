// SPDX-License-Identifier: BSD-2-Clause
//
// What address spaces need of the checker's world (docs/lld/address-spaces.md, Tests): the
// entries of a few pages, the records and the frames' lists, and for each CPU the root that
// it has loaded and what it may have translated. Made in the setup closure.
//
// An entry is an atomic word, so that a CPU's walker may read a value that is no longer the
// last. A CPU has every entry of its root that its walker could read at any moment since it
// last dropped the page, as `Tlbs` does for the kernel's pages.
//
// The world also checks what must hold at every step:
//
// - A frame is not freed while it is mapped or held, or while a CPU has a translation of it.
// - A page is not given a frame while a CPU still has a translation of it to another: clear,
//   shoot down, then enter.
// - A space is not touched after its last reference, and its tables are not freed while a
//   CPU walks them.
//
// The planted bugs that are here make the world forget to do something that the code asks.
import Arch
import Check
@testable import Core
import KernelFoundation

/// The pages of a model's space, and its frames.
public let checkedSpacePages = 2

final class SpaceParts {
    var cores: [UnsafeMutablePointer<SpaceCore<CheckedWorld>>] = []
    var entries: [[Check.Atomic<UInt64>]] = []
    var references: [Ghost] = []
    var records: [[Check.Plain<UInt64>]] = []
    /// A bit for each record that is out.
    var recordsOut: Ghost?
    var first: [Check.Plain<UInt64>] = []
    var last: [Check.Plain<UInt64>] = []
    var holds: [Check.Plain<UInt64>] = []
    /// 0: an object's. 1: it has left it, and is held. 2: free.
    var states: [Check.Plain<UInt64>] = []
    var lock: CheckedWorld.Lock?
    var down: ShootDown<CheckedWorld>?
    var states_: UnsafeMutablePointer<ShootDownCpu<CheckedWorld>>?
    var cpus = 0
    /// The frames that the pages may name.
    var frames = 2
    var records_ = 4
    /// By CPU: a bit, as in `cached`, where it may write.
    var writable: [Ghost] = []
    /// By CPU: the number of the space whose root it has loaded, or 0.
    var current: [Ghost] = []
    /// By CPU: a bit for each page and frame that it may translate to.
    var cached: [Ghost] = []
    /// By CPU: where its bit is, for the planted bugs of a switch.
    var bit: [Int: (word: Check.Atomic<UInt64>, bits: UInt64)] = [:]
    var lateBit: [Int: () -> Void] = [:]

    func drop() {
        for core in cores {
            core.deinitialize(count: 1)
            core.deallocate()
        }
        states_?.deinitialize(count: cpus)
        states_?.deallocate()
        (cores, entries, references, records, first, last, holds, states, current, cached) = ([], [], [], [], [], [], [], [], [], [])
        writable = []
        recordsOut = nil
        lock = nil
        down = nil
        states_ = nil
        (bit, lateBit) = ([:], [:])
    }
}

/// The page that an entry's word is for a frame, and whether it may be written.
private func word(_ entry: SpaceEntry) -> UInt64 {
    switch entry {
    case .none: 0
    case .kept(let frame): 1 | UInt64(frame) << 8
    case .page(let frame, let protection, _): 2 | UInt64(protection.rawValue) << 4 | UInt64(frame) << 8
    }
}

private func entryOf(_ word: UInt64) -> SpaceEntry {
    switch word & 3 {
    case 1: .kept(UInt32(word >> 8))
    case 2: .page(UInt32(word >> 8), Protection(rawValue: UInt8(word >> 4 & 7))!, .normal)
    default: .none
    }
}

extension SpaceParts {
    func translation(_ page: Int, _ entry: UInt64) -> UInt64 {
        guard case .page(let frame, _, _) = entryOf(entry) else { return 0 }
        return 1 << UInt64(page * frames + Int(frame))
    }

    /// `translation`, if it lets a CPU write.
    func writing(_ page: Int, _ entry: UInt64) -> UInt64 {
        guard case .page(_, let protection, _) = entryOf(entry), protection.contains(.write) else { return 0 }
        return translation(page, entry)
    }

    func translations(ofFrame frame: Int) -> UInt64 {
        var bits: UInt64 = 0
        for page in 0..<checkedSpacePages { bits |= 1 << UInt64(page * frames + frame) }
        return bits
    }

    func translations(ofPage page: Int) -> UInt64 {
        (1 << UInt64(frames) - 1) << UInt64(page * frames)
    }
}

/// The tables of one space: a word for each page.
public struct CheckedTables: EntryTables, ~Copyable {
    unowned let world: CheckedWorld
    let number: Int
    let words: [Check.Atomic<UInt64>]

    public var root: Address<Physical> { Address(UInt64(number) * 0x1000) }
    public var pageLimit: UInt64 { UInt64(checkedSpacePages) }
    public func makePlace(_ page: UInt64) throws(Errno) {}
    public func entry(_ page: UInt64) -> SpaceEntry { entryOf(words[Int(page)].load(ordering: .acquiring)) }
    public func map(_ page: UInt64, _ frame: UInt32, _ protection: Protection, _ type: MemoryType) throws(Errno) {
        world.stores(number, Int(page), word(.page(frame, protection, type)), words[Int(page)])
    }
    public func keep(_ page: UInt64, _ frame: UInt32) { world.stores(number, Int(page), word(.kept(frame)), words[Int(page)]) }
    public func clear(_ page: UInt64) { world.stores(number, Int(page), 0, words[Int(page)]) }
    public func next(_ page: UInt64, before end: UInt64) -> UInt64? {
        var at = page
        while at < min(end, UInt64(words.count)) {
            if words[Int(at)].load(ordering: .acquiring) != 0 { return at }
            at += 1
        }
        return nil
    }
    public func firstPlace(_ page: UInt64, before end: UInt64) -> UInt64 { min(page, end) }
    public func freeSome() -> Bool {
        let parts = world.spaces!
        for cpu in 0..<parts.cpus where parts.current[cpu].load() == UInt64(number) {
            world.abandon("tables are freed that CPU \(cpu) walks")
        }
        return true
    }
}

/// The pages of a shoot-down's range, or all.
enum CheckedSpaces {
    static func pages(_ start: UInt64, _ count: Int) -> Range<Int>? {
        count == 0 ? nil : Int(start >> 12)..<Int(start >> 12) + count
    }
}

extension SpaceParts {
    /// Drops what `cpu` has of these pages, or of all. Its walker may fill an entry again at
    /// once, if it can still read it.
    func forget(_ cpu: Int, pages: Range<Int>?) {
        let number = Int(current[cpu].load())
        var has = cached[cpu].load(), may = writable[cpu].load()
        for page in 0..<checkedSpacePages where pages?.contains(page) ?? true {
            has &= ~translations(ofPage: page)
            may &= ~translations(ofPage: page)
            if number != 0 {
                for value in entries[number - 1][page].walkable(onCPU: cpu) {
                    has |= translation(page, value)
                    may |= writing(page, value)
                }
            }
        }
        cached[cpu].store(has)
        writable[cpu].store(may)
    }

    func hasRoot(_ cpu: Int, _ root: UInt64) -> Bool { current[cpu].load() * 0x1000 == root }
}

extension CheckedWorld: SpaceWorld {
    public typealias Tables = CheckedTables

    // MARK: Making a model, in the setup closure

    /// `cpus` CPUs, and the kernel's shoot-down among them.
    public func makeSpaces(cpus: Int, frames: Int = 2, records: Int = 4) {
        precondition(frames * checkedSpacePages <= 64)
        let parts = SpaceParts()
        spaces = parts
        parts.cpus = cpus
        parts.frames = frames
        parts.records_ = records
        presets["cpus on#0"] = 1 << UInt64(cpus) - 1
        let states = UnsafeMutablePointer<ShootDownCpu<CheckedWorld>>.allocate(capacity: cpus)
        parts.states_ = states
        parts.down = ShootDown(self, states: states, count: cpus, second: 1, clock: { 0 })
        parts.lock = makeLock("mapping list", .mappingLists)
        parts.recordsOut = model.ghost()
        for record in 0..<records {
            parts.records.append((0..<4).map { model.plain("record \(record) word \($0)", 0) })
        }
        for frame in 0..<frames {
            parts.first.append(model.plain("first of frame \(frame)", 0))
            parts.last.append(model.plain("last of frame \(frame)", 0))
            parts.holds.append(model.plain("holds of frame \(frame)", 0))
            parts.states.append(model.plain("state of frame \(frame)", 0))
        }
        for cpu in 0..<cpus {
            parts.current.append(model.ghost())
            parts.cached.append(model.ghost())
            parts.writable.append(model.ghost())
            _ = cpu
        }
    }

    /// A space in the middle of its life. `entries` are its pages that are mapped, readable,
    /// to a frame, those in `written` writable too, and `loadedOn` the CPUs that have its
    /// root.
    public func addSpace(entries: [Int: Int] = [:], written: Set<Int> = [], loadedOn: [Int] = []) -> SpaceRef {
        let parts = spaces!
        let number = parts.cores.count + 1
        var words: [Check.Atomic<UInt64>] = []
        var cached: UInt64 = 0, may: UInt64 = 0
        for page in 0..<checkedSpacePages {
            let rights: Protection = written.contains(page) ? .read.union(.write) : .read
            let initial = entries[page].map { word(.page(UInt32($0), rights, .normal)) } ?? 0
            words.append(model.atomic("page \(page) of space \(number)", initial))
            cached |= parts.translation(page, initial)
            may |= parts.writing(page, initial)
        }
        parts.entries.append(words)
        parts.references.append(model.ghost(1))
        var users: UInt64 = 0
        for cpu in loadedOn {
            users |= 1 << UInt64(cpu)
            parts.current[cpu].store(UInt64(number))
            parts.cached[cpu].store(cached)
            parts.writable[cpu].store(may)
        }
        // Its set of CPUs is the four words of this number.
        presets["space cpus#\((number - 1) * 4)"] = users
        let place = UnsafeMutablePointer<SpaceCore<CheckedWorld>>.allocate(capacity: 1)
        place.initialize(to: SpaceCore(self, CheckedTables(world: self, number: number, words: words)))
        parts.cores.append(place)
        return SpaceRef(UInt64(number))
    }

    /// A record for a mapping that `addSpace` made. In the order in which they are added, the
    /// first is the oldest.
    public func addRecord(_ frame: Int, _ space: SpaceRef, page: Int) {
        let parts = spaces!
        let out = parts.recordsOut!.load()
        let index = (~out).trailingZeroBitCount
        parts.recordsOut!.store(out | 1 << UInt64(index))
        let address = UInt64(index + 1) * 32
        let first = parts.first[frame].value
        parts.records[index] = [
            model.plain("record \(index) space", space.rawValue), model.plain("record \(index) page", UInt64(page)),
            model.plain("record \(index) next", first), model.plain("record \(index) previous", 0),
        ]
        if first != 0 { parts.records[Int(first / 32) - 1][3] = model.plain("record before \(index)", address) }
        parts.first[frame] = model.plain("first of frame \(frame) with \(index)", address)
        if parts.last[frame].value == 0 { parts.last[frame] = model.plain("last of frame \(frame) with \(index)", address) }
    }

    // MARK: The CPUs' side

    func stores(_ number: Int, _ page: Int, _ value: UInt64, _ entry: Check.Atomic<UInt64>) {
        let parts = spaces!
        entry.store(value, ordering: .releasing)
        let new = parts.translation(page, value)
        if new == 0 { return }
        for cpu in 0..<parts.cpus where parts.current[cpu].load() == UInt64(number) {
            let has = parts.cached[cpu].load()
            if has & parts.translations(ofPage: page) & ~new != 0 {
                abandon("page \(page) of space \(number) gets a frame while CPU \(cpu) has it mapped to another")
            }
            parts.cached[cpu].store(has | new)
            parts.writable[cpu].store(parts.writable[cpu].load() | parts.writing(page, value))
        }
    }

    public func loadUserRoot(_ root: Address<Physical>) {
        let parts = spaces!
        let cpu = model.currentCPU()
        // Planted: the old root's bit goes before the new one is loaded.
        if model.mutated("the bit cleared before the root is loaded"), let old = parts.bit[cpu],
           parts.current[cpu].load() != 0 {
            _ = old.word.bitwiseAnd(~old.bits, ordering: .releasing)
        }
        model.step("loads a root")
        parts.current[cpu].store(root.rawValue / 0x1000)
        parts.forget(cpu, pages: nil)
        if let add = parts.lateBit.removeValue(forKey: cpu) { add() }
    }

    public func loadKernelRoot() {
        let parts = spaces!
        let cpu = model.currentCPU()
        // Planted: as in `loadUserRoot`.
        if model.mutated("the bit cleared before the root is loaded"), let old = parts.bit[cpu] {
            _ = old.word.bitwiseAnd(~old.bits, ordering: .releasing)
        }
        model.step("loads the kernel's root")
        parts.current[cpu].store(0)
        parts.cached[cpu].store(0)
        parts.writable[cpu].store(0)
    }

    func addToSpace(_ word: Check.Atomic<UInt64>, _ bits: UInt64, _ ordering: UpdateOrdering) -> UInt64 {
        let parts = spaces!
        let cpu = model.currentCPU()
        parts.bit[cpu] = (word, bits)
        // Planted: after the root is loaded.
        if model.mutated("the bit set after the root is loaded") {
            parts.lateBit[cpu] = { _ = word.bitwiseOr(bits, ordering: ordering) }
            return 0
        }
        return word.bitwiseOr(bits, ordering: ordering).oldValue
    }

    public func invalidateHere(userPage page: UInt64) { invalidateUserHere(page << 12, pages: 1) }

    public func shootDown(_ first: UInt64, pages: UInt64, of space: SpaceRef, _ context: inout Sleepable) {
        if model.mutated("no shoot-down of a space") { return }
        spaces!.down!.shootDown(first << 12, pages: Int(pages), of: self[space: space].user, &context)
    }

    public func shootDownAll(_ context: inout Sleepable) {
        spaces!.down!.shootDown(PageRange(start: Address(0), pages: 1 << 20), &context)
    }

    /// The handler of the interrupt between CPUs, on `cpu`.
    public func answerSpaces(onCPU cpu: Int) {
        model.interrupt(onCPU: cpu) { [unowned self] in
            var context = InInterrupt()
            spaces!.down!.answer(&context)
        }
    }

    // MARK: Spaces, records and frames

    public subscript(space space: SpaceRef) -> SpaceCore<CheckedWorld> {
        @_unsafeSelfDependentResult borrow {
            if spaces!.references[Int(space.rawValue) - 1].load() == 0 { abandon("a space that has gone is touched") }
            return spaces!.cores[Int(space.rawValue) - 1].pointee
        }
    }

    public func refer(to space: SpaceRef) {
        // Planted: who removes mappings takes no reference.
        if model.mutated("no reference to the space") { return }
        let count = spaces!.references[Int(space.rawValue) - 1]
        if count.load() == 0 { abandon("a space that has gone is referred to") }
        count.store(count.load() + 1)
    }
    public func release(_ space: SpaceRef) {
        if model.mutated("no reference to the space") { return }
        drop(space)
    }
    /// The owner's reference, after `end`.
    public func drop(_ space: SpaceRef) {
        let count = spaces!.references[Int(space.rawValue) - 1]
        count.store(count.load() - 1)
    }

    public func takeRecord() -> UInt64 {
        let out = spaces!.recordsOut!
        let index = (~out.load()).trailingZeroBitCount
        if index >= spaces!.records_ { return 0 }
        out.store(out.load() | 1 << UInt64(index))
        return UInt64(index + 1) * 32
    }
    public func giveRecord(_ record: UInt64) {
        let out = spaces!.recordsOut!
        let bit: UInt64 = 1 << (record / 32 - 1)
        if out.load() & bit == 0 { abandon("a record is given back twice") }
        out.store(out.load() & ~bit)
    }
    public func load(record: UInt64, _ word: Int) -> UInt64 { spaces!.records[Int(record / 32) - 1][word].load() }
    public func store(record: UInt64, _ word: Int, _ value: UInt64) {
        spaces!.records[Int(record / 32) - 1][word].store(value)
    }

    public func withMappingList<C: Context & ~Copyable, R>(
        _ frame: UInt32, _ context: inout C, _ body: (inout Spinning) -> R
    ) -> R {
        withLock(spaces!.lock!, &context, body)
    }
    /// With objects, the frames are theirs, and their states say what a frame is.
    private func live(_ frame: UInt32) {
        let isFree = objects == nil ? spaces!.states[Int(frame)].load() == 2
            : objects!.states[Int(frame)].value == CheckedFrame.freed.rawValue
        if isFree { abandon("frame \(frame) is used after it was freed") }
    }
    public func mappings(_ frame: UInt32) -> (first: UInt64, last: UInt64) {
        (spaces!.first[Int(frame)].load(), spaces!.last[Int(frame)].load())
    }
    public func setMappings(_ frame: UInt32, first: UInt64, last: UInt64) {
        live(frame)
        spaces!.first[Int(frame)].store(first)
        spaces!.last[Int(frame)].store(last)
    }
    public func holds(_ frame: UInt32) -> UInt32 {
        // Planted: who removes mappings does not look at them.
        if model.mutated("holds not looked at") { return 0 }
        return UInt32(spaces!.holds[Int(frame)].load())
    }
    public func addHold(_ frame: UInt32) {
        live(frame)
        // Planted: an entry is taken out with no hold.
        if model.mutated("no holds") { return }
        spaces!.holds[Int(frame)].store(spaces!.holds[Int(frame)].load() + 1)
    }
    public func dropHold(_ frame: UInt32) -> Bool {
        if model.mutated("no holds") { return false }
        let count = spaces!.holds[Int(frame)].load()
        if count == 0 { abandon("frame \(frame) has no hold to drop") }
        spaces!.holds[Int(frame)].store(count - 1)
        if objects != nil { return count == 1 && objects!.states[Int(frame)].load() == CheckedFrame.left.rawValue }
        return count == 1 && spaces!.states[Int(frame)].load() == 1
    }
    public func freeHeldFrame(_ frame: UInt32) {
        if objects != nil {
            change(frame, .left, .taken)
            freeFrame(frame)
            return
        }
        expectUnused(frame)
        spaces!.states[Int(frame)].store(2)
    }
    /// What must hold of a frame that is freed.
    func expectUnused(_ frame: UInt32) {
        let parts = spaces!
        live(frame)
        if parts.first[Int(frame)].load() != 0 { abandon("frame \(frame) is freed while it is mapped") }
        if parts.holds[Int(frame)].load() != 0 { abandon("frame \(frame) is freed while it is held") }
        for cpu in 0..<parts.cpus where parts.cached[cpu].load() & parts.translations(ofFrame: Int(frame)) != 0 {
            model.expect(false, "frame \(frame) is freed while CPU \(cpu) has a translation of it")
        }
    }
    /// What the frame's object does when it lets go of it, under the list's lock.
    public func leaveFrame(_ frame: UInt32) {
        var context = Sleepable()
        let isFree = withMappingList(frame, &context) { _ in
            if mappings(frame).first != 0 { abandon("frame \(frame) leaves its object while it is mapped") }
            if spaces!.holds[Int(frame)].load() == 0 { return true }
            spaces!.states[Int(frame)].store(1)
            return false
        }
        if isFree { freeHeldFrame(frame) }
    }
    public func prepareMapping(_ frame: UInt32, _ protection: Protection) { live(frame) }

    // MARK: Looking, without a step

    public func peekEntry(_ space: SpaceRef, _ page: Int) -> SpaceEntry {
        entryOf(spaces!.entries[Int(space.rawValue) - 1][page].value)
    }
    /// Whether any CPU may translate this page of the space, which it has loaded, to `frame`.
    public func isTranslated(_ space: SpaceRef, page: Int, frame: Int) -> Bool {
        let parts = spaces!
        for cpu in 0..<parts.cpus where parts.current[cpu].load() == space.rawValue {
            if parts.cached[cpu].load() & 1 << UInt64(page * parts.frames + frame) != 0 { return true }
        }
        return false
    }
    /// Whether this CPU may write `frame` through what it has translated of the page. For a
    /// program's store, which is one step with this look: interrupts are masked around both.
    public func mayWrite(page: Int, frame: Int) -> Bool {
        let parts = spaces!
        return parts.writable[model.currentCPU()].load() & 1 << UInt64(page * parts.frames + frame) != 0
    }
    public func peekFrameIsFree(_ frame: Int) -> Bool { spaces!.states[frame].value == 2 }

    /// Nil when every record is on the list of the frame that its entry names, no hold is
    /// left and every entry that is not empty is a mapping.
    public func spacesAreWrong() -> String? {
        let parts = spaces!
        var listed = 0
        for frame in 0..<parts.frames {
            if parts.holds[frame].value != 0 { return "frame \(frame) is still held" }
            var record = parts.first[frame].value
            while record != 0 {
                let words = parts.records[Int(record / 32) - 1]
                let space = Int(words[0].value), page = Int(words[1].value)
                guard case .page(let found, _, _) = entryOf(parts.entries[space - 1][page].value), found == frame else {
                    return "a record of frame \(frame) names page \(page) of space \(space), which does not map it"
                }
                listed += 1
                record = words[2].value
            }
        }
        var mapped = 0
        for (number, words) in parts.entries.enumerated() {
            for (page, entry) in words.enumerated() {
                if case .kept = entryOf(entry.value) { return "page \(page) of space \(number + 1) is left kept" }
                if parts.translation(page, entry.value) != 0 { mapped += 1 }
            }
        }
        if mapped != listed { return "\(mapped) mappings and \(listed) records" }
        if parts.recordsOut!.value.nonzeroBitCount != listed { return "a record is lost" }
        return nil
    }
}
