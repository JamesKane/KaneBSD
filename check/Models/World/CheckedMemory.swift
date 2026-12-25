// SPDX-License-Identifier: BSD-2-Clause
//
// What `kernel-memory`'s code needs of the checker's world: the TLBs, and the words of the
// magazines (docs/lld/kernel-memory.md, Tests).
import Arch
import Check
import Core
import KernelFoundation

/// A few pages of the kernel's space, each mapped to memory of its own, and what each CPU
/// has cached of them.
///
/// The model may add an entry to a CPU's TLB at any moment while the page table has one.
/// More entries can only make a run fail, and no code can see them, so the worst case is
/// enough: a CPU has every entry that its walker could read at any moment since its last
/// invalidation of the page. A walker that could read a value later, could read it right
/// after the invalidation too, since what a CPU may read only shrinks, and nothing here
/// maps a page again. So the entries are worked out at each invalidation, as one bit for
/// each page and CPU, and filling them is no step.
public final class Tlbs {
    private let world: CheckedWorld
    private var entries: [Check.Atomic<UInt64>] = []
    /// By CPU: the pages whose memory it may still have an entry for.
    private let cached: [Ghost]
    /// The CPUs that run on the kernel's table, and so must never have a stale entry.
    private let live: Ghost
    /// The pages whose memory has been used for something else.
    private let reused: Ghost
    /// The CPUs whose interrupts are lost.
    private let deaf: Ghost

    private var model: Model { world.model }

    /// `starting` are CPUs that are not on yet. An interrupt sent to one of them is lost
    /// until its handler has looked at what is pending, so that what the design says of a
    /// lost interrupt is held to.
    public static func make(_ world: CheckedWorld, pages: Int, cpus: Int, starting: Set<Int> = []) -> Tlbs {
        let tlbs = Tlbs(world, pages: pages, cpus: cpus, starting: starting)
        world.tlbs = tlbs
        return tlbs
    }

    private init(_ world: CheckedWorld, pages: Int, cpus: Int, starting: Set<Int>) {
        self.world = world
        let model = world.model
        entries = (0..<pages).map { model.atomic("entry \($0)", 1) }
        let all: UInt64 = 1 << UInt64(pages) - 1
        cached = (0..<cpus).map { _ in model.ghost(all) }
        var on: UInt64 = 0, lost: UInt64 = 0
        for cpu in 0..<cpus {
            if starting.contains(cpu) { lost |= 1 << UInt64(cpu) } else { on |= 1 << UInt64(cpu) }
        }
        live = model.ghost(on)
        reused = model.ghost()
        deaf = model.ghost(lost)
    }

    /// What `ShootDown`'s set of CPUs that are on begins with.
    public var cpusOn: UInt64 { live.load() }

    public static func range(_ page: Int, pages: Int = 1) -> PageRange {
        PageRange(start: Address(0x1000_0000 + UInt64(page) * 4096), pages: pages)
    }

    /// Clears the entry of the table, as the kernel does.
    public func unmap(_ page: Int) { entries[page].store(0, ordering: .relaxed) }

    /// The memory that the page was mapped to is used for something else.
    public func reuse(_ page: Int) {
        reused.store(reused.load() | 1 << UInt64(page))
        let live = live.load()
        for cpu in cached.indices where live & 1 << UInt64(cpu) != 0 {
            model.expect(cached[cpu].load() & 1 << UInt64(page) == 0,
                         "the memory of page \(page) is reused, and CPU \(cpu) has an entry for it")
        }
    }

    /// A starting CPU has done all that it does before it turns interrupts on.
    public func comesUp(_ cpu: Int) {
        world.joining.remove(cpu)
        live.store(live.load() | 1 << UInt64(cpu))
        deaf.store(deaf.load() & ~(1 << UInt64(cpu)))
        model.expect(cached[cpu].load() & reused.load() == 0, "CPU \(cpu) comes up with an entry for memory that is reused")
    }

    func isDeaf(_ cpu: Int) -> Bool { deaf.load() & 1 << UInt64(cpu) != 0 }
    func hears(_ cpu: Int) {
        if isDeaf(cpu) { deaf.store(deaf.load() & ~(1 << UInt64(cpu))) }
    }

    /// Drops what `cpu` has of the pages of `range`, or of all. Its walker may fill an entry
    /// again at once, if it can still read it.
    func forget(_ cpu: Int, _ range: PageRange?) {
        var has = cached[cpu].load()
        for page in entries.indices {
            let address = Self.range(page).start.rawValue
            if let range, !(address >= range.start.rawValue && address < range.start.rawValue + UInt64(range.pages) * 4096) {
                continue
            }
            if entries[page].walkable(onCPU: cpu).contains(1) { has |= 1 << UInt64(page) } else { has &= ~(1 << UInt64(page)) }
        }
        cached[cpu].store(has)
    }
}

/// The words of a few magazines.
public final class Magazines {
    private let world: CheckedWorld
    public let count: Int
    public let capacity: Int
    /// For each: the count, the items, and the link.
    private var words: [[Check.Plain<UInt64>]]
    /// The magazine last linked into a list, by who did it.
    private var linked: [Int: UInt64] = [:]
    private var seenLoaded: [Int: UInt64] = [:]
    private var stale: [Int: UInt64] = [:]
    /// The CPUs that are in their handler: the checker does not tell.
    private var handling: Set<Int> = []

    private var model: Model { world.model }

    /// Magazines 1 to `count`. `contents` are the items of those that begin with some.
    public static func make(_ world: CheckedWorld, count: Int, capacity: Int, contents: [Int: [UInt64]] = [:],
                            links: [Int: UInt64] = [:]) -> Magazines {
        let magazines = Magazines(world, count: count, capacity: capacity, contents: contents, links: links)
        world.magazines = magazines
        return magazines
    }

    private init(_ world: CheckedWorld, count: Int, capacity: Int, contents: [Int: [UInt64]], links: [Int: UInt64]) {
        self.world = world
        self.count = count
        self.capacity = capacity
        let model = world.model
        words = (1...count).map { magazine in
            let items = contents[magazine] ?? []
            var words = [model.plain("magazine \(magazine) count", UInt64(items.count))]
            for place in 0..<capacity {
                words.append(model.plain("magazine \(magazine) item \(place)", place < items.count ? items[place] : 0))
            }
            words.append(model.plain("magazine \(magazine) link", links[magazine] ?? 0))
            return words
        }
    }

    /// See `Model.atDrop`.
    func drop() {
        words = []
        (linked, seenLoaded, stale, handling) = ([:], [:], [:], [])
    }

    private func word(_ magazine: Magazine, _ word: Int) -> Check.Plain<UInt64>? {
        let number = Int(magazine.rawValue)
        let place = word == Magazine.capacity + 1 ? capacity + 1 : word
        guard number >= 1, number <= count, place >= 0, place <= capacity + 1, word <= capacity || word == Magazine.capacity + 1
        else {
            model.expect(false, "word \(word) of magazine \(number): it holds more than it can, or is none")
            return nil
        }
        return words[number - 1][place]
    }

    func load(_ magazine: Magazine, _ word: Int) -> UInt64 { self.word(magazine, word)?.load() ?? 0 }
    func store(_ magazine: Magazine, _ word: Int, _ value: UInt64) {
        if word == Magazine.capacity + 1 { linked[who] = magazine.rawValue }
        self.word(magazine, word)?.store(value)
    }

    /// For the last check: the count, the items, and what it links to.
    public func contents(_ magazine: Int) -> (count: Int, items: [UInt64], link: UInt64) {
        let words = words[magazine - 1]
        let count = Int(words[0].value)
        return (count, (0..<min(count, capacity)).map { words[1 + $0].value }, words[capacity + 1].value)
    }

    /// The thread, or for a handler a number of its own.
    private var who: Int {
        let cpu = model.currentCPU()
        return handling.contains(cpu) ? -1 - cpu : model.currentThread()
    }

    /// Around the body of a handler.
    public func inHandler(_ body: () -> Void) {
        let cpu = model.currentCPU()
        handling.insert(cpu)
        body()
        handling.remove(cpu)
    }

    /// A list was stored to.
    func listed(_ head: UInt64) {
        // Planted: what was just put on a list is put on it again.
        if head != 0, linked[who] == head, model.mutated("a magazine put back twice") {
            word(Magazine(head), Magazine.capacity + 1)?.store(head)
        }
    }

    // Planted: what a thread read of `loaded` before interrupts were on, it uses again after.

    /// The thread has made a magazine, with interrupts on.
    public func madeMagazine() {
        if model.mutated("a magazine used after interrupts were on") { stale[who] = seenLoaded[who] }
    }
    func loaded(_ value: UInt64) -> UInt64 {
        if let old = stale[who] { return old }
        seenLoaded[who] = value
        return value
    }
    func storedLoaded() { stale[who] = nil }
}

extension CheckedWorld: MemoryWorld {
    public func invalidateHere(_ range: PageRange) { invalidate(range) }

    public func invalidateHere() {
        if skipsFlush.remove(model.currentCPU()) != nil { return }
        invalidate(nil)
    }

    private func invalidate(_ range: PageRange?) {
        let cpu = model.currentCPU()
        // Planted: held back until the answer has been sent.
        if defersNext.remove(cpu) != nil {
            deferred[cpu] = .some(range)
            return
        }
        model.step("invalidates")
        tlbs?.forget(cpu, range)
        // Everything is the programs' too.
        if range == nil { spaces?.forget(cpu, pages: nil) }
    }

    /// A handler has read a request, so the invalidation that comes now is the one it answers.
    func loadedRequest() {
        if model.mutated("answered before invalidating") { defersNext.insert(model.currentCPU()) }
    }

    func invalidateWhatWasDeferred() {
        let cpu = model.currentCPU()
        guard let range = deferred.removeValue(forKey: cpu) else { return }
        model.step("invalidates, after its answer")
        tlbs?.forget(cpu, range)
    }

    func hold(_ store: @escaping () -> Void) { held[model.currentThread(), default: []].append(store) }
    func release() {
        for store in held.removeValue(forKey: model.currentThread()) ?? [] { store() }
    }

    public func invalidateOthers(_ range: PageRange, _ cpus: CpuSet) {
        model.step("invalidates the others")
        cpus.forEach { tlbs?.forget(Int($0), range) }
    }

    public func invalidateUserHere(_ start: UInt64, pages: Int) {
        model.step("invalidates a program's pages")
        spaces!.forget(model.currentCPU(), pages: CheckedSpaces.pages(start, pages))
    }
    public func invalidateUserOthers(_ start: UInt64, pages: Int, _ cpus: CpuSet) {
        model.step("invalidates a program's pages on the others")
        cpus.forEach { spaces!.forget(Int($0), pages: CheckedSpaces.pages(start, pages)) }
    }
    public func hasUserRoot(_ root: UInt64) -> Bool { spaces!.hasRoot(model.currentCPU(), root) }

    public func load(_ magazine: Magazine, _ word: Int) -> UInt64 { magazines!.load(magazine, word) }
    public func store(_ magazine: Magazine, _ word: Int, _ value: UInt64) { magazines!.store(magazine, word, value) }
}
