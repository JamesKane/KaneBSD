// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation
import Maps

// What the lock of a program's map guards, and what is done to it while it is held
// exclusively (docs/lld/address-spaces.md, The parts, Removing a range, Stacks). Where a
// mapping goes and what is refused are stock's rules; the numbers of its calls are not here.

/// Where things may be in a program's memory. All in pages.
public struct MapLayout: BitwiseCopyable, Sendable {
    /// The first page that may be mapped, and the one after the last.
    public var first: UInt64
    public var end: UInt64
    /// Where the program's image begins, and where the largest data segment would end. A
    /// hint between the two is moved to the second, and what has no hint goes from there.
    public var text: UInt64
    public var heapEnd: UInt64

    public init(first: UInt64, end: UInt64, text: UInt64, heapEnd: UInt64) {
        self.first = first
        self.end = end
        self.text = text
        self.heapEnd = heapEnd
    }
}

/// The limits of a process that the map keeps to. All in pages.
public struct MapLimits: BitwiseCopyable, Sendable {
    /// `RLIMIT_AS`: everything but guards.
    public var addressSpace = UInt64.max
    /// `RLIMIT_STACK`: the main stack.
    public var stack = UInt64.max
    /// `kern.sgrowsiz`: a stack grows by at least this.
    public var stackStep: UInt64 = 32

    public init() {}
}

/// A mapping that is asked for. All in pages.
public struct MapRequest<W: ObjectWorld>: ~Copyable {
    public enum Place: Sendable {
        /// Where there is room, at `hint` or after it. 0: no hint.
        case anywhere(hint: UInt64)
        /// There, in place of what is there.
        case fixed(UInt64)
        /// There, where nothing may be.
        case exclusive(UInt64)
    }

    public enum Contents: Sendable {
        /// Zeros, or `object` from `offset` on.
        case memory
        /// No access.
        case guardPages
        /// A stack of at most this many pages, which grows downwards into them and never
        /// takes the last `guardPages`. The main stack is the one that `RLIMIT_STACK` limits.
        case stack(guardPages: UInt64, isMain: Bool)
    }

    public var place: Place
    public var pages: UInt64
    /// A power of 2.
    public var alignment: UInt64 = 1
    public var protection: Protection
    public var maximum: Protection = .all
    /// Writes are seen by all who map the same object, and by children of `fork`.
    public var isShared = false
    public var contents = Contents.memory
    /// A file's object, say, from `offset` on. A private mapping of it never writes it. What
    /// the object needs of its vnode, whoever offers it has put into the object.
    public var object: W.ObjectUse? = nil
    public var offset: UInt64 = 0

    public init(_ place: Place, pages: UInt64, _ protection: Protection) {
        self.place = place
        self.pages = pages
        self.protection = protection
    }
}

/// The map of one program, and its counts.
public struct ProgramMap<W: ObjectWorld>: ~Copyable {
    let world: W
    var areas: EntryMap<MapArea<W>>
    public let layout: MapLayout
    public var limits: MapLimits
    /// The pages of everything but guards and gaps.
    public private(set) var size: UInt64 = 0
    /// The data segment that `break` moves the end of, in pages: where it starts, 0 when the
    /// program has none, and how many it has.
    var dataStart: UInt64 = 0
    var dataPages: UInt64 = 0
    /// Where the main stack and its gap are, and how many pages the stack has.
    var mainStack: PageSpan? = nil
    private(set) var mainStackPages: UInt64 = 0
    /// Anonymous memory without a hint is looked for from here, so that it lies together.
    var anonymousHint: UInt64

    public init(_ world: W, _ layout: MapLayout, _ limits: MapLimits = MapLimits()) {
        self.world = world
        self.layout = layout
        self.limits = limits
        areas = EntryMap(first: layout.first, end: layout.end)
        anonymousHint = layout.heapEnd
    }

    /// The range, if all of it can be mapped. `EINVAL`.
    public borrowing func checked(_ range: PageSpan) throws(Errno) -> PageSpan {
        if range.first < layout.first || range.end > layout.end { throw .EINVAL }
        return range
    }

    private borrowing func isCounted(_ kind: AreaKind) -> Bool { kind != .guardPages && kind != .stackGap }

    private mutating func count(_ kind: AreaKind, _ pages: PageSpan, added: Bool) {
        if !isCounted(kind) { return }
        if added { size += pages.count } else { size -= pages.count }
        if kind == .stack, let main = mainStack, main.contains(pages.first) {
            if added { mainStackPages += pages.count } else { mainStackPages -= pages.count }
        }
    }

    /// Puts an entry where there is nothing. Needs one spare.
    mutating func insert(_ area: consuming MapArea<W>, at pages: PageSpan, _ spares: inout SpareNodes<MapArea<W>>) {
        count(area.kind, pages, added: true)
        var joined = JoinedEntries<MapArea<W>>()
        areas.insert(area, at: pages, &spares, joined: &joined)
    }

    /// Takes the entries of the range out of the map. Needs two spares. Their objects are the
    /// caller's to end, once the pages are gone from the tables and the map is given back.
    mutating func cut(_ range: PageSpan, _ spares: inout SpareNodes<MapArea<W>>,
                      into removed: inout RemovedEntries<MapArea<W>>) {
        var cursor = range.first
        while cursor < range.end {
            let found = areas.withEntry(atOrAfter: cursor) { pages, area in (pages, area.kind) }
            guard let (pages, kind) = found, pages.first < range.end else { break }
            count(kind, PageSpan(first: max(pages.first, range.first), end: min(pages.end, range.end)), added: false)
            cursor = pages.end
        }
        areas.cut(range, &spares, into: &removed)
    }

    // MARK: Placing

    private borrowing func gap(_ pages: UInt64, from start: UInt64, _ alignment: UInt64) -> UInt64? {
        areas.lowestGap(pages: pages, atOrAbove: start, alignment: alignment)
    }

    /// Where the request goes. `EINVAL`, `ENOMEM`.
    mutating func find(_ request: borrowing MapRequest<W>) throws(Errno) -> PageSpan {
        let pages = request.pages, alignment = request.alignment
        if pages == 0 || alignment == 0 || alignment & (alignment - 1) != 0 { throw .EINVAL }
        if pages > layout.end { throw .ENOMEM }
        switch request.place {
        case .fixed(let at), .exclusive(let at):
            if at & (alignment - 1) != 0 { throw .EINVAL }
            if at < layout.first || at >= layout.end || pages > layout.end - at { throw .EINVAL }
            let range = PageSpan(first: at, count: pages)
            if case .exclusive = request.place {
                var isTaken = false
                areas.forEach(in: range) { _, _ in isTaken = true }
                if isTaken { throw .ENOMEM }
            }
            return range
        case .anywhere(var hint):
            if hint != 0 && hint >= layout.text && hint < layout.heapEnd { hint = layout.heapEnd }
            var isClustered = false
            if hint == 0, case .memory = request.contents {
                isClustered = !request.isShared && request.object == nil && request.protection != .none
            }
            let start = hint == 0 ? layout.heapEnd : hint
            var found = isClustered ? gap(pages, from: anonymousHint, alignment) : nil
            if found == nil { found = gap(pages, from: start, alignment) }
            if found == nil && start > layout.heapEnd { found = gap(pages, from: layout.heapEnd, alignment) }
            guard let at = found else { throw .ENOMEM }
            if isClustered && at < anonymousHint { anonymousHint = at }
            return PageSpan(first: at, count: pages)
        }
    }

    // MARK: Mapping

    /// Makes the mapping at `range`, which `find` said, after `cut` if something was there.
    /// Needs one spare of each. `EINVAL`, `EACCES`, `ENOMEM`: nothing is changed then, and
    /// the caller asks with `check` before it cuts.
    mutating func place(
        _ request: inout MapRequest<W>, at range: PageSpan, _ spares: inout SpareNodes<MapArea<W>>,
        _ second: inout SpareNodes<MapArea<W>>
    ) {
        let protection = request.protection, maximum = request.maximum
        let inheritance: Inheritance = request.isShared ? .share : .copy
        switch request.contents {
        case .guardPages:
            insert(MapArea(world, .guardPages, .none, maximum: .none, inheritance), at: range, &spares)
        case .memory:
            var area = MapArea(world, request.isShared ? .sharedMemory : .privateMemory, protection,
                               maximum: maximum, inheritance)
            if let object = request.object.take() {
                area.setObject(object, offset: request.offset)
                area.needsCopy = !request.isShared
            }
            insert(area, at: range, &spares)
        case .stack(let guardPages, let isMain):
            let top = min(limits.stackStep, range.count - guardPages)
            if isMain {
                mainStack = range
                mainStackPages = 0
            }
            if top < range.count {
                insert(MapArea(world, .stackGap, protection, maximum: maximum, inheritance, guardPages: guardPages),
                       at: PageSpan(first: range.first, end: range.end - top), &spares)
            }
            insert(MapArea(world, .stack, protection, maximum: maximum, inheritance),
                   at: PageSpan(first: range.end - top, end: range.end), &second)
        }
    }

    /// What a request must be, apart from where. `EINVAL`, `EACCES`, `ENOMEM`.
    borrowing func check(_ request: borrowing MapRequest<W>) throws(Errno) {
        if !request.maximum.contains(request.protection) { throw .EACCES }
        var pages = request.pages
        switch request.contents {
        case .guardPages:
            if request.object != nil { throw .EINVAL }
            return
        case .stack(let guardPages, _):
            if request.object != nil || pages <= guardPages || !request.protection.contains(.read.union(.write)) {
                throw .EINVAL
            }
            pages = min(limits.stackStep, pages - guardPages)
        case .memory:
            if request.object != nil {
                let (end, overflow) = request.offset.addingReportingOverflow(pages)
                if overflow || end > PageNode.pageLimit { throw .EINVAL }
            }
        }
        if size > limits.addressSpace || pages > limits.addressSpace - size { throw .ENOMEM }
    }

    // MARK: Stacks

    /// Makes the stack reach down to `page`, which is in a gap (Stacks). False: stock's rules
    /// refuse it. `ENOMEM`. Needs three spares.
    mutating func grow(to page: UInt64, _ spares: inout SpareNodes<MapArea<W>>) -> Bool {
        let gap = areas.withEntry(at: page) { pages, area -> (PageSpan, Protection, Protection, Inheritance, UInt64)? in
            area.kind == .stackGap ? (pages, area.protection, area.maximum, area.inheritance, area.guardPages) : nil
        }
        // Another has grown it.
        guard let found = gap, let found else { return true }
        let (pages, protection, maximum, inheritance, guardPages) = found
        let isStack = areas.withEntry(at: pages.end) { _, area in area.kind == .stack } ?? false
        if !isStack || protection == .none { return false }
        let need = pages.end - page
        if guardPages >= pages.count || need > pages.count - guardPages { return false }
        let isMain = mainStack?.contains(page) ?? false
        if isMain && (mainStackPages > limits.stack || need > limits.stack - mainStackPages) { return false }
        var grown = (need + limits.stackStep - 1) / limits.stackStep * limits.stackStep
        grown = min(grown, pages.count - guardPages)
        if isMain { grown = min(grown, limits.stack - mainStackPages) }
        if size > limits.addressSpace || grown > limits.addressSpace - size { return false }
        let range = PageSpan(first: pages.end - grown, end: pages.end)
        var removed = RemovedEntries<MapArea<W>>()
        areas.cut(range, &spares, into: &removed)
        insert(MapArea(world, .stack, protection, maximum: maximum, inheritance), at: range, &spares)
        return true
    }
}
