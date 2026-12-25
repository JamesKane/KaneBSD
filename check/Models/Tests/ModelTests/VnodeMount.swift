// SPDX-License-Identifier: BSD-2-Clause
//
// A mount in the checker's world, for the kernel's `LifeWorld` steps (services/vfs/Life.swift
// and Gates.swift). Its table, its vnodes and their locks are words and locks of the model.
//
// It checks what must hold at every release of the table's lock: a vnode that is *active*
// has a use, and one that is *cached* has none. And what a filesystem would feel: no number
// has two nodes, no node is made or used once the filesystem is unmounted, and nothing is
// written while the write section is suspended.
import Check
import CheckedWorld
@testable import Core
import KernelFoundation
@testable import Vfs

/// What `SpinLock` is in the kernel.
final class Box<Value: Waitable & ~Copyable>: WaitLock where Value.Threads == CheckedWorld {
    unowned let world: CheckedWorld
    let lock: CheckedWorld.Lock
    var value: Value
    var beforeRelease: () -> Void = {}

    init(_ world: CheckedWorld, _ value: consuming Value) {
        self.world = world
        lock = world.makeLock("box", .object)
        self.value = value
    }

    func locked(_ context: inout Sleepable, next: (borrowing Bool, inout Masked) -> Void,
                _ body: (inout Value, inout Spinning) -> Bool) -> Bool {
        world.withLock(lock, &context, thenMasked: next) { spinning in
            let result = body(&value, &spinning)
            beforeRelease()
            return result
        }
    }
}

/// A vnode, by its number in the pool.
struct ModelVnode: Equatable { let n: Int }
/// One use of it.
struct ModelUse { let n: Int }

/// What there is of one vnode.
struct ModelRecord {
    let id, stage, isListed, isCondemned, node, isRemoved, putOffAt: Plain<UInt64>
    let uses, isDue: Check.Atomic<UInt64>
}

struct ModelNames: VnodeNames, ~Copyable {
    typealias Threads = CheckedWorld
    typealias Handle = ModelVnode
    typealias User = ModelUse

    let waiters: WaitQueue<CheckedWorld>
    let records: [ModelRecord]
    private let putOffs, puts, busy, refusing: Plain<UInt64>

    init(_ world: CheckedWorld, _ records: [ModelRecord], _ model: Model) {
        waiters = WaitQueue(world)
        self.records = records
        putOffs = model.plain("put off")
        puts = model.plain("puts")
        busy = model.plain("in progress")
        refusing = model.plain("refusing")
    }

    func find(_ id: UInt64, _: inout Spinning) -> ModelVnode? {
        for (n, record) in records.enumerated() where record.isListed.load() != 0 && record.id.load() == id {
            return ModelVnode(n: n)
        }
        return nil
    }
    mutating func enter(_ vnode: ModelVnode, _: inout Spinning) { records[vnode.n].isListed.store(1) }
    mutating func remove(_ vnode: ModelVnode, _: inout Spinning) { records[vnode.n].isListed.store(0) }
    func next(_ cursor: inout TableCursor, _: inout Spinning) -> ModelVnode? {
        while cursor.bucket < records.count {
            let n = cursor.bucket
            cursor.bucket += 1
            if records[n].isListed.load() != 0 { return ModelVnode(n: n) }
        }
        return nil
    }

    func stage(of vnode: ModelVnode, _: inout Spinning) -> Stage {
        Stage(rawValue: UInt8(records[vnode.n].stage.load()))!
    }
    mutating func setStage(_ stage: Stage, of vnode: ModelVnode, _: inout Spinning) {
        records[vnode.n].stage.store(UInt64(stage.rawValue))
    }
    func isCondemned(_ vnode: ModelVnode, _: inout Spinning) -> Bool { records[vnode.n].isCondemned.load() != 0 }
    mutating func condemn(_ vnode: ModelVnode, _: inout Spinning) { records[vnode.n].isCondemned.store(1) }
    func isLastUseDue(_ vnode: ModelVnode) -> Bool { records[vnode.n].isDue.load(ordering: .relaxed) != 0 }

    func uses(of vnode: ModelVnode) -> UInt32 { UInt32(records[vnode.n].uses.wrappingAdd(0, ordering: .acquiring).oldValue) }
    mutating func addUse(of vnode: ModelVnode, _: inout Spinning) -> ModelUse {
        _ = records[vnode.n].uses.wrappingAdd(1, ordering: .relaxed)
        return ModelUse(n: vnode.n)
    }
    mutating func giveBackUnlessLast(of vnode: ModelVnode, _: inout Spinning) -> Bool {
        let uses = records[vnode.n].uses
        var old = uses.load(ordering: .relaxed)
        while old > 1 {
            let (done, now) = uses.compareExchange(
                expected: old, desired: old - 1, successOrdering: .releasing, failureOrdering: .relaxed)
            if done { return true }
            old = now
        }
        return false
    }
    mutating func giveBackUse(of vnode: ModelVnode, _: inout Spinning) -> Bool {
        let old = records[vnode.n].uses.wrappingSubtract(1, ordering: .acquiringAndReleasing).oldValue
        return old == 1
    }

    mutating func putOff(_ vnode: ModelVnode, _: inout Spinning) {
        puts.store(puts.load() + 1)
        records[vnode.n].putOffAt.store(puts.load())
        putOffs.store(putOffs.load() + 1)
    }
    mutating func takePutOff(_: inout Spinning) -> ModelVnode? {
        var oldest: (at: UInt64, n: Int)? = nil
        for (n, record) in records.enumerated() {
            let at = record.putOffAt.load()
            if at != 0 && at < oldest?.at ?? .max { oldest = (at, n) }
        }
        guard let found = oldest else { return nil }
        records[found.n].putOffAt.store(0)
        putOffs.store(putOffs.load() - 1)
        return ModelVnode(n: found.n)
    }
    var putOffCount: Int { Int(putOffs.load()) }
    var inProgress: Int {
        get { Int(busy.load()) }
        set { busy.store(UInt64(newValue)) }
    }
    var isRefusing: Bool {
        get { refusing.load() != 0 }
        set { refusing.store(newValue ? 1 : 0) }
    }
}

/// A vnode that is there when the model begins.
struct Preset {
    var id: UInt64
    var stage: Stage = .cached
    var uses: UInt64 = 0
    var isDue = false
    var isRemoved = false
    var isCondemned = false
}

/// What is planted in a step, when the model says so.
enum VnodePlant {
    case nothing
    /// PLANTED: the stage is changed outside the table's lock.
    case claimOutsideLock
    /// PLANTED: who has waited does not look again.
    case noSecondLook
    /// PLANTED: the count and the stage are changed in two steps.
    case countThenStage
    /// PLANTED: the write section has one class.
    case oneClass
    /// PLANTED: unmounting leaves the table open.
    case tableLeftOpen
}


/// A vnode's lock, held exclusively only.
private final class VnodeLock {
    let word: SleepLockWord<CheckedWorld>
    init(_ world: CheckedWorld) { word = SleepLockWord(world, spins: 0) }
}

final class ModelMount: LifeWorld {
    typealias Threads = CheckedWorld

    let model: Model
    let threads: CheckedWorld
    let plant: VnodePlant
    /// The most vnodes that the model makes.
    private let poolSize: Int
    let records: [ModelRecord]
    let names: Box<ModelNames>
    let writes: Box<WriteGate<CheckedWorld>>
    let crossings: Box<Crossings<CheckedWorld>>
    private let locks: [VnodeLock]
    /// The vnodes that were made. Part of the state, and no step.
    private let made: Ghost
    /// By thread: how many vnode locks and write sections it holds, after which it must put off.
    private let holding: [Ghost]
    /// What the filesystem writes, and how often by number of vnode.
    let disk: [Plain<UInt64>]
    /// No step: what the checks look at.
    let isUnmounted, writingNow, isSuspendedByOther, isUncovered: Ghost

    init(_ rig: Rig, _ presets: [Preset], plant: VnodePlant = .nothing, poolSize: Int = 3) {
        let model = rig.model, world = rig.world
        self.poolSize = poolSize
        self.model = model
        threads = world
        self.plant = plant
        var records: [ModelRecord] = []
        for n in 0..<poolSize {
            let preset = n < presets.count ? presets[n] : nil
            records.append(ModelRecord(
                id: model.plain("id \(n)", preset?.id ?? 0),
                stage: model.plain("stage \(n)", UInt64(preset?.stage.rawValue ?? Stage.making.rawValue)),
                isListed: model.plain("listed \(n)", preset == nil || preset!.stage == .dead ? 0 : 1),
                isCondemned: model.plain("condemned \(n)", preset?.isCondemned == true ? 1 : 0),
                node: model.plain("node \(n)", preset == nil || preset!.stage == .dead ? 0 : 1),
                isRemoved: model.plain("removed \(n)", preset?.isRemoved == true ? 1 : 0),
                putOffAt: model.plain("put off at \(n)"),
                uses: model.atomic("uses \(n)", preset?.uses ?? 0),
                isDue: model.atomic("due \(n)", preset?.isDue == true ? 1 : 0)))
        }
        self.records = records
        names = Box(world, ModelNames(world, records, model))
        writes = Box(world, WriteGate(world))
        crossings = Box(world, Crossings(world))
        var locks: [VnodeLock] = []
        for n in 0..<poolSize {
            locks.append(VnodeLock(world))
            world.names(sleepLock: n, Self.number(n))
        }
        self.locks = locks
        made = model.ghost(UInt64(presets.count))
        holding = (0..<8).map { _ in model.ghost() }
        disk = (0..<poolSize).map { model.plain("disk \($0)") }
        isUnmounted = model.ghost()
        writingNow = model.ghost()
        isSuspendedByOther = model.ghost()
        isUncovered = model.ghost()
        names.beforeRelease = { [unowned self] in checkTable() }
    }

    private static func number(_ n: Int) -> UInt64 { UInt64(n + 1) * 64 }

    private func checkTable() {
        for (n, record) in records.enumerated() where record.isListed.value != 0 {
            let stage = Stage(rawValue: UInt8(record.stage.value))!, uses = record.uses.value
            model.expect(stage != .active || uses != 0, "vnode \(n) is active and has no use")
            model.expect(stage != .cached || uses == 0, "vnode \(n) is cached and has a use")
            model.expect(stage != .dead, "vnode \(n) is dead and in the table")
        }
    }

    // MARK: For the model's threads

    private func hold(_ by: Int) {
        let mine = holding[model.currentThread()]
        mine.store(mine.load() &+ UInt64(bitPattern: Int64(by)))
    }

    /// A change: in the first class of the write section.
    func change(_ body: (inout Sleepable) -> Void) {
        var context = Sleepable()
        do throws(Errno) { try enterFirst(&context) } catch { return threads.abandon("a change was not let in") }
        hold(1)
        body(&context)
        hold(-1)
        leaveFirst(&context)
    }

    func lock(_ n: Int) {
        var context = Sleepable()
        // The kernel panics for a chain of waits that closes: the model fails first.
        locks[n].word.take(threads, Self.number(n), &context) { [threads] _, _, _ in
            threads.abandon("a chain of waits closes")
        }
        hold(1)
    }
    func unlock(_ n: Int) {
        var context = Sleepable()
        hold(-1)
        locks[n].word.release(threads, Self.number(n), &context)
    }

    /// Under the lock, as a change to a file: `lastUse` then has something to write.
    func dirty(_ use: ModelUse) {
        lock(use.n)
        if records[use.n].node.load() != 0 { records[use.n].isDue.store(1, ordering: .relaxed) }
        unlock(use.n)
    }

    func end(_ use: ModelUse, _ how: Ending = .here) {
        let uses = records[use.n].uses
        var old = uses.load(ordering: .relaxed)
        while old > 1 {
            let (done, now) = uses.compareExchange(
                expected: old, desired: old - 1, successOrdering: .releasing, failureOrdering: .relaxed)
            if done { return }
            old = now
        }
        var context = Sleepable()
        giveBackLast(ModelVnode(n: use.n), how, &context)
    }

    func vnode(_ id: UInt64, _ options: FindOptions = .none) -> ModelUse? {
        var context = Sleepable()
        do throws(Refusal) {
            return try find(id, options, &context, fill: { (vnode, context) throws(Refusal) in fill(vnode) },
                            use: { ModelUse(n: $0.n) })
        } catch {
            return nil
        }
    }

    func makeFile(_ id: UInt64) -> ModelUse? {
        var context = Sleepable()
        do throws(Refusal) {
            return try make(id, &context, fill: { (vnode, context) throws(Refusal) in fill(vnode) },
                            use: { ModelUse(n: $0.n) })
        } catch {
            return nil
        }
    }

    /// The filesystem's `node`.
    private func fill(_ vnode: ModelVnode) {
        model.expect(isUnmounted.load() == 0, "a node is made after the filesystem was unmounted")
        let id = records[vnode.n].id.load()
        for (n, record) in records.enumerated() where n != vnode.n && record.id.value == id {
            model.expect(record.node.value == 0 || record.isRemoved.value != 0, "two nodes for one number")
        }
        lock(vnode.n)
        records[vnode.n].node.store(1)
        unlock(vnode.n)
    }

    // MARK: LifeWorld

    func withNames<R: ~Copyable>(_ body: (borrowing Box<ModelNames>) -> R) -> R { body(names) }
    func withGate<R: ~Copyable>(_ body: (borrowing Box<WriteGate<CheckedWorld>>) -> R) -> R { body(writes) }
    func withCrossings<R: ~Copyable>(_ body: (borrowing Box<Crossings<CheckedWorld>>) -> R) -> R { body(crossings) }

    func newVnode(_ id: UInt64, _ context: inout Sleepable) throws(Refusal) -> ModelVnode {
        let n = Int(made.load())
        if n >= poolSize {
            threads.abandon("the pool of vnodes is used up")
            throw .errno(.ENOMEM)
        }
        made.store(UInt64(n + 1))
        records[n].id.store(id)
        records[n].uses.store(1, ordering: .relaxed)
        return ModelVnode(n: n)
    }

    func locked(_ vnode: ModelVnode, waits: Bool, asks: Bool, _ context: inout Sleepable,
                _ isToGo: (LastUseResult, inout Sleepable) -> Bool) -> Looked {
        let n = vnode.n, record = records[n]
        if waits {
            lock(n)
        } else {
            if !locks[n].word.tryTake(threads) { return .busy }
            hold(1)
        }
        var result = LastUseResult.notAsked
        if asks && record.node.load() != 0 { result = lastUse(n) }
        if isToGo(result, &context) && record.node.load() != 0 {
            record.node.store(0)
            record.isDue.store(0, ordering: .relaxed)
        }
        unlock(n)
        return .done
    }

    private func lastUse(_ n: Int) -> LastUseResult {
        model.expect(isSuspendedByOther.load() == 0 || writes.value.owner.value == threads.currentThread().rawValue,
                     "a lastUse while the mount is suspended")
        writingNow.store(writingNow.load() + 1)
        disk[n].store(disk[n].load() + 1)
        writingNow.store(writingNow.load() - 1)
        if records[n].isRemoved.load() != 0 { return .reclaim }
        records[n].isDue.store(0, ordering: .relaxed)
        return .keep
    }

    func beforeRetry(_ work: Retry?, _ context: inout Sleepable) {}
    func mustPutOff() -> Bool { holding[model.currentThread()].load() != 0 }
    func notePutOff(_ context: inout Sleepable) {}
    func fault(_ what: StaticString) { threads.abandon("\(what)") }
    func warn(_ what: StaticString) { threads.abandon("\(what)") }
    func finishDroppedUses(_ context: inout Sleepable) {}
    func unmountFilesystem(_ context: inout Sleepable) {
        model.expect(records.allSatisfy { $0.node.value == 0 }, "a node is left when the filesystem is unmounted")
        isUnmounted.store(1)
    }
    func uncover(_ context: inout Sleepable) { isUncovered.store(1) }

    // MARK: Steps with a planted bug, and the kernel's own when none is planted

    func claimCached(_ vnode: ModelVnode, _ context: inout Sleepable) -> Bool {
        if plant != .claimOutsideLock { return kernelClaimCached(vnode, &context) }
        let claim = inNames(&context) { names, spinning in
            names.stage(of: vnode, &spinning) == .cached && names.uses(of: vnode) == 0
        }
        // CHANGED: after the lock.
        if claim { records[vnode.n].stage.store(UInt64(Stage.reclaiming.rawValue)) }
        return claim
    }

    func ask(_ id: UInt64, _ options: FindOptions, isMaking: Bool, _ context: inout Sleepable)
        -> Answer<ModelVnode, ModelUse> {
        if plant != .noSecondLook { return kernelAsk(id, options, isMaking: isMaking, &context) }
        var seen: ModelVnode? = nil
        return awaitNames(&context) { names, spinning -> Answer<ModelVnode, ModelUse>? in
            // CHANGED: what was found before the wait is taken for what is there.
            guard let vnode = seen ?? names.find(id, &spinning) else { return .absent }
            switch names.stage(of: vnode, &spinning) {
            case .making, .reclaiming:
                seen = vnode
                return nil
            default:
                if seen == nil { names.setStage(.active, of: vnode, &spinning) }
                return .found(names.addUse(of: vnode, &spinning))
            }
        }
    }

    func beginLastUse(_ vnode: ModelVnode, _ context: inout Sleepable) -> Bool {
        if plant != .countThenStage { return kernelBeginLastUse(vnode, &context) }
        // CHANGED: the count under one hold of the lock, and the stage under another. For a
        // use whose `lastUse` is not due.
        let isLast = inNames(&context) { names, spinning in
            switch names.stage(of: vnode, &spinning) {
            case .reclaiming, .dead:
                _ = names.giveBackUse(of: vnode, &spinning)
                return false
            default:
                if names.giveBackUnlessLast(of: vnode, &spinning) { return false }
                return names.giveBackUse(of: vnode, &spinning)
            }
        }
        if isLast { inNames(&context) { names, spinning in names.setStage(.cached, of: vnode, &spinning) } }
        return false
    }

    // CHANGED in these three: with one class, the second is counted and closed as the first.
    func tryEnterSecond(_ context: inout Sleepable) -> Bool {
        if plant != .oneClass { return kernelTryEnterSecond(&context) }
        let me = threads.currentThread().rawValue
        return underLock(writes, &context) { gate, _ in
            if gate.closed.load() != 0 && gate.owner.load() != me { return false }
            gate.first.store(gate.first.load() + 1)
            return true
        }
    }
    func enterSecond(_ context: inout Sleepable) {
        if plant != .oneClass { return kernelEnterSecond(&context) }
        let me = threads.currentThread().rawValue
        waitUnder(writes, threads, &context, "writes") { gate, _ -> Void? in
            if gate.closed.load() != 0 && gate.owner.load() != me { return nil }
            gate.first.store(gate.first.load() + 1)
            return ()
        }
    }
    func leaveSecond(_ context: inout Sleepable) {
        if plant != .oneClass { return kernelLeaveSecond(&context) }
        leaveFirst(&context)
    }

    func refuseNewVnodes(_ context: inout Sleepable) {
        if plant != .tableLeftOpen { return kernelRefuseNewVnodes(&context) }
        // CHANGED: nothing, and what `refuseIfIdle` set is taken back.
        inNames(&context) { names, _ in names.isRefusing = false }
    }
}
