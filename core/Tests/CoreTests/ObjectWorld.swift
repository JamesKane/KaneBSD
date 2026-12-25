// SPDX-License-Identifier: BSD-2-Clause
@testable import Core
import KernelFoundation

// Memory objects in the host's world: their frames are numbers with one word of contents,
// and the ender is a list that the test empties.

extension ObjectRef: Hashable {
    public func hash(into hasher: inout Hasher) { hasher.combine(rawValue) }
}

/// What a `HostWorld` has of memory objects. It panics where the kernel's frames would.
final class HostObjects {
    struct Frame: Equatable {
        enum State: Equatable {
            /// Taken, and no object's.
            case taken
            case object(ObjectRef, page: UInt64)
            /// It has left its object, and is held.
            case left
        }
        var state = State.taken
        var contents: UInt64 = 0xbaad_f00d
        var holds = 0
        /// The list of mappings, and whether the instruction cache agrees with the frame.
        var first: UInt64 = 0, last: UInt64 = 0
        var isFetchable = false
    }

    fileprivate var cores: [ObjectRef: UnsafeMutablePointer<ObjectCore<HostWorld>>] = [:]
    var uses: [ObjectRef: Int] = [:]
    var dropped: [ObjectRef] = []
    var frames: [UInt32: Frame] = [:]
    /// Index nodes that are out.
    var nodes: Set<UInt64> = []
    var made = 0
    var destroyed = 0
    var framesTaken = 0
    var framesFreed = 0
    private var lastRef: UInt64 = 0
    private var lastFrame: UInt32 = 0
    /// Allocations of frames, nodes and objects: each `failEvery`th fails. 0: none.
    var failEvery = 0 { didSet { asked = 0 } }
    private var asked = 0
    var refused = 0
    /// The allocation that fails, counted from here. 0: none.
    var failAt = 0

    var live: Int { cores.count }

    func isRefused() -> Bool {
        if failAt != 0 {
            failAt -= 1
            if failAt == 0 {
                refused += 1
                return true
            }
        }
        if failEvery == 0 { return false }
        asked += 1
        if asked % failEvery != 0 { return false }
        refused += 1
        return true
    }

    fileprivate func newRef() -> ObjectRef {
        lastRef += 1
        // Never used again, so a stale one is found.
        return ObjectRef(lastRef * 16)
    }
    fileprivate func newFrame() -> UInt32 {
        lastFrame += 1
        return lastFrame
    }
}

struct HostNodes: PageNodes {
    let objects: HostObjects

    func take() -> UInt64 {
        if objects.isRefused() { return 0 }
        let memory = UnsafeMutableRawPointer.allocate(byteCount: PageNode.bytes, alignment: 8)
        // As the debug build fills a new item.
        memory.initializeMemory(as: UInt8.self, repeating: 0xa5, count: PageNode.bytes)
        let node = UInt64(UInt(bitPattern: memory))
        objects.nodes.insert(node)
        return node
    }

    func give(_ node: UInt64) {
        precondition(objects.nodes.remove(node) != nil, "a node is given back twice")
        UnsafeMutableRawPointer(bitPattern: UInt(node))!.deallocate()
    }
}

/// One use of an object. Dropping it is allowed, and the last is then on a list.
struct HostUse: ~Copyable {
    // Trivial, so that `discard` is allowed.
    fileprivate let objects: Unmanaged<HostObjects>
    let ref: ObjectRef

    fileprivate init(_ objects: HostObjects, _ ref: ObjectRef) {
        self.objects = .passUnretained(objects)
        self.ref = ref
    }

    /// Gives it back, or says that it is the last.
    fileprivate static func giveBackUnlessLast(_ objects: HostObjects, _ ref: ObjectRef) -> Bool {
        let count = objects.uses[ref]!
        precondition(count >= 1, "a use of an ended object")
        if count == 1 { return false }
        objects.uses[ref] = count - 1
        return true
    }

    fileprivate consuming func leak() -> ObjectRef {
        let ref = ref
        discard self
        return ref
    }

    deinit {
        let objects = objects.takeUnretainedValue()
        if !HostUse.giveBackUnlessLast(objects, ref) { objects.dropped.append(ref) }
    }
}

extension HostWorld {
    /// A world with a CPU and a thread, which a wait asks for even when it need not sleep.
    static func withThread() -> HostWorld {
        let world = HostWorld()
        world.addCpu()
        world.state.current[0] = world.addThread()
        return world
    }
}

extension HostWorld: ObjectWorld {
    typealias Slots = PageIndex<HostNodes>
    typealias ObjectUse = HostUse

    subscript(object: ObjectRef) -> ObjectCore<HostWorld> {
        @_unsafeSelfDependentResult borrow {
            precondition(objects.cores[object] != nil, "an object that has ended is touched")
            return objects.cores[object]!.pointee
        }
    }

    func makeSlots() -> Slots { PageIndex(HostNodes(objects: objects)) }

    /// A new object with its first use.
    func make(_ kind: ObjectKind, pages: UInt64) throws(Errno) -> HostUse {
        if objects.isRefused() { throw .ENOMEM }
        let ref = objects.newRef()
        let place = UnsafeMutablePointer<ObjectCore<HostWorld>>.allocate(capacity: 1)
        place.initialize(to: ObjectCore(self, kind, pages: pages))
        objects.cores[ref] = place
        objects.uses[ref] = 1
        objects.made += 1
        return HostUse(objects, ref)
    }

    func object(_ use: borrowing HostUse) -> ObjectRef { use.ref }
    func share(_ use: borrowing HostUse) -> HostUse {
        precondition(objects.uses[use.ref]! >= 1)
        objects.uses[use.ref]! += 1
        return HostUse(objects, use.ref)
    }
    func keep(_ use: consuming HostUse) -> UInt64 { use.leak().rawValue }
    func takeBack(_ word: UInt64) -> HostUse { HostUse(objects, ObjectRef(word)) }
    func endUnlessLast(_ use: consuming HostUse) -> ObjectRef? {
        let ref = use.leak()
        return HostUse.giveBackUnlessLast(objects, ref) ? nil : ref
    }
    func giveBackLastUse(_ object: ObjectRef, _: inout Spinning) -> Bool {
        objects.uses[object]! -= 1
        return objects.uses[object]! == 0
    }
    /// No model of a vnode holds a reference, so the object goes now.
    func forget(_ object: ObjectRef) {
        let place = objects.cores[object]!
        var context = Sleepable()
        place.pointee.freePages(self, &context)
        place.deinitialize(count: 1)
        place.deallocate()
        objects.cores[object] = nil
        objects.uses[object] = nil
        objects.destroyed += 1
    }
    func hasOneUse(_ object: ObjectRef, _: inout Spinning) -> Bool { objects.uses[object] == 1 }
    func makeObject(pages: UInt64) throws(Errno) -> HostUse { try make(.anonymous, pages: pages) }

    func takeFrame() throws(Errno) -> UInt32 {
        if objects.isRefused() { throw .ENOMEM }
        let frame = objects.newFrame()
        objects.frames[frame] = HostObjects.Frame()
        objects.framesTaken += 1
        return frame
    }
    func freeFrame(_ frame: UInt32) {
        precondition(objects.frames[frame]?.state == .taken, "a frame is freed twice, or while an object has it")
        precondition(objects.frames[frame]!.holds == 0, "a held frame is freed")
        objects.frames[frame] = nil
        objects.framesFreed += 1
    }
    func zero(_ frame: UInt32) { objects.frames[frame]!.contents = 0 }
    func copy(_ from: UInt32, to: UInt32) { objects.frames[to]!.contents = objects.frames[from]!.contents }
    func enter(_ frame: UInt32, _ object: ObjectRef, page: UInt64) {
        precondition(objects.frames[frame]?.state == .taken, "a frame gets a second object")
        objects.frames[frame]!.state = .object(object, page: page)
    }
    func move(_ frame: UInt32, to object: ObjectRef, page: UInt64) {
        guard case .object = objects.frames[frame]!.state else { preconditionFailure("no object's frame moves") }
        objects.frames[frame]!.state = .object(object, page: page)
    }
    func leave(_ frame: UInt32) -> Bool {
        guard case .object = objects.frames[frame]!.state else { preconditionFailure("no object's frame leaves") }
        if objects.frames[frame]!.holds == 0 {
            objects.frames[frame]!.state = .taken
            return true
        }
        objects.frames[frame]!.state = .left
        return false
    }
    func removeMappings(_ frame: UInt32, _ context: inout Sleepable) { removeAllMappings(frame, &context) }

    // MARK: For tests

    func hold(_ frame: UInt32) { objects.frames[frame]!.holds += 1 }
    /// A hold ends, and frees what no object has.
    func letGo(_ frame: UInt32) {
        if dropHold(frame) { freeHeldFrame(frame) }
    }

    /// What the ender does.
    func finishDropped() {
        var context = Sleepable()
        while let object = objects.dropped.popLast() { end(lastUseOf: object, &context) }
    }

    func contents(_ frame: UInt32) -> UInt64 { objects.frames[frame]!.contents }
    func write(_ frame: UInt32, _ value: UInt64) { objects.frames[frame]!.contents = value }
}
