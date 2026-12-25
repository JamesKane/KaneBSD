// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation

// A vnode's life (docs/lld/vnode-layer.md): the stages with the use count, the table from a
// number to its vnode, and how they end. Written against a world, so that the model checker
// runs it. The kernel's world is a mount.
//
// All moves of a stage are made under the lock of the mount's table. That is why the design
// wants this in lib/; it cannot be there, since it sleeps, and that is core's.

enum Stage: UInt8, BitwiseCopyable, Sendable {
    /// In the table, so that a second thread that looks for it waits.
    case making = 1
    /// It has uses.
    case active
    /// None, but still in the table with its node.
    case cached
    /// Its node is being freed. Whoever looks for the number waits.
    case reclaiming
    /// No node, and out of the table.
    case dead
}

/// How a vnode is asked for by its number.
public struct FindOptions: BitFlags {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    /// `EWOULDBLOCK` instead of waiting while somebody makes or reclaims it. For who has
    /// something else locked than its parent.
    public static var doNotWait: FindOptions { FindOptions(rawValue: 1) }
    /// Also during a forced unmount, which waits for the caller to finish.
    public static var neededToFinish: FindOptions { FindOptions(rawValue: 2) }
}

/// Where a walk over a table stands.
struct TableCursor: BitwiseCopyable {
    var bucket = 0
    /// Only those that were entered before this one are still to come.
    var before = UInt64.max
    init() {}
}

/// One mount's table of vnodes, the list of the last uses that were put off, and what both
/// need. All of it is used under the table's lock.
protocol VnodeNames: Waitable, ~Copyable {
    /// Keeps a vnode's memory.
    associatedtype Handle: ~Copyable
    /// One use of a vnode, which keeps it active.
    associatedtype User: ~Copyable

    borrowing func find(_ id: UInt64, _: inout Spinning) -> Handle?
    mutating func enter(_ vnode: borrowing Handle, _: inout Spinning)
    mutating func remove(_ vnode: borrowing Handle, _: inout Spinning)
    /// The next vnode of a walk, which others entered and removed do not disturb.
    borrowing func next(_ cursor: inout TableCursor, _: inout Spinning) -> Handle?

    borrowing func stage(of vnode: borrowing Handle, _: inout Spinning) -> Stage
    mutating func setStage(_ stage: Stage, of vnode: borrowing Handle, _: inout Spinning)
    /// Its `lastUse` said *reclaim* while somebody else had a use.
    borrowing func isCondemned(_ vnode: borrowing Handle, _: inout Spinning) -> Bool
    mutating func condemn(_ vnode: borrowing Handle, _: inout Spinning)
    /// What the filesystem last said to `needsLastUse`.
    borrowing func isLastUseDue(_ vnode: borrowing Handle) -> Bool

    /// The newest count, after which what was done through the uses that are gone is seen.
    borrowing func uses(of vnode: borrowing Handle) -> UInt32
    mutating func addUse(of vnode: borrowing Handle, _: inout Spinning) -> User
    /// Gives one back if there is another, in one step. False: the caller's is the only one,
    /// and still counts. Then no other can come or go while the table's lock is held.
    mutating func giveBackUnlessLast(of vnode: borrowing Handle, _: inout Spinning) -> Bool
    /// True when none is left.
    mutating func giveBackUse(of vnode: borrowing Handle, _: inout Spinning) -> Bool

    /// Its use still counts.
    mutating func putOff(_ vnode: borrowing Handle, _: inout Spinning)
    /// The oldest that was put off.
    mutating func takePutOff(_: inout Spinning) -> Handle?
    var putOffCount: Int { get }
    /// How many were taken off the list and are not finished with.
    var inProgress: Int { get set }
    /// Set by a forced unmount: no new vnode.
    var isRefusing: Bool { get set }
}

/// What `lastUse` came to, if it was asked.
enum LastUseResult: Equatable, Sendable {
    case notAsked, keep, reclaim
    /// It met an error, which the mount keeps.
    case failed
}

/// What a hold of a vnode's lock came to.
enum Looked: Equatable, Sendable {
    case done
    /// The lock was not to be had.
    case busy
    /// `lastUse` wants this done first, with no lock held, and to be asked again.
    case again(Retry?)
}

/// Who gives a last use back.
enum Ending: Equatable, Sendable {
    /// The thread that ends the use. It may hold locks, and then `lastUse` is put off.
    case here
    /// The vnode ender, which waits for no lock and no write section.
    case ender
    /// Whoever unmounts, which holds no vnode and so may wait.
    case unmounting
}

/// What the table said to who asks for a number.
enum Answer<Handle: ~Copyable, User: ~Copyable>: ~Copyable {
    /// It was there: a use of it has been added.
    case found(User)
    /// It is there, and nothing was done: for `make`.
    case old(Handle)
    case absent
    case busy
    case refused
    /// The table has what it must not.
    case dead
}

/// What the third step of a last use decided.
enum Verdict: Equatable, Sendable {
    case done
    /// The node goes now, and the use is given back.
    case reclaim
    /// `keep`: the use stays, and the first step is made again.
    case again
}

/// What the life of a mount's vnodes runs on. The steps that have a default here are
/// requirements too, so that a model can plant a bug in one.
protocol LifeWorld: ~Copyable {
    associatedtype Threads: ExecWorld
    associatedtype NamesLock: WaitLock & ~Copyable where NamesLock.Value: VnodeNames, NamesLock.Value.Threads == Threads
    associatedtype GateLock: WaitLock & ~Copyable where GateLock.Value == WriteGate<Threads>
    associatedtype CrossingLock: WaitLock & ~Copyable where CrossingLock.Value == Crossings<Threads>
    typealias Handle = NamesLock.Value.Handle
    typealias User = NamesLock.Value.User

    var threads: Threads { get }
    borrowing func withNames<R: ~Copyable>(_ body: (borrowing NamesLock) -> R) -> R
    borrowing func withGate<R: ~Copyable>(_ body: (borrowing GateLock) -> R) -> R
    borrowing func withCrossings<R: ~Copyable>(_ body: (borrowing CrossingLock) -> R) -> R

    /// A vnode without a node, whose one use is the maker's. `ENOMEM`.
    borrowing func newVnode(_ id: UInt64, _ context: inout Sleepable) throws(Refusal) -> Handle
    /// Takes the vnode's lock exclusively. `lastUse` is run first if `asks` and there is a
    /// node. Then `isToGo` is told what it said, and if it says true the node is reclaimed,
    /// all in one hold. `isToGo` is not called for `busy` and `again`.
    borrowing func locked(
        _ vnode: borrowing Handle, waits: Bool, asks: Bool, _ context: inout Sleepable,
        _ isToGo: (LastUseResult, inout Sleepable) -> Bool
    ) -> Looked
    /// What `lastUse` asked for, in the write section and with no lock held.
    borrowing func beforeRetry(_ work: Retry?, _ context: inout Sleepable)
    /// Whether this thread must leave a `lastUse` to the vnode ender.
    borrowing func mustPutOff() -> Bool
    /// Something was added to the list of those put off.
    borrowing func notePutOff(_ context: inout Sleepable)
    /// Something that the checks of the design forbid.
    borrowing func fault(_ what: StaticString)
    /// Something that goes on and on.
    borrowing func warn(_ what: StaticString)

    // For `unmount`.
    borrowing func finishDroppedUses(_ context: inout Sleepable)
    borrowing func unmountFilesystem(_ context: inout Sleepable)
    /// The covered directory no longer names the mount.
    borrowing func uncover(_ context: inout Sleepable)

    // Steps that a model may plant a bug in. By default each is the kernel's step of the same
    // name, with `kernel` before it, below and in Gates.swift.
    borrowing func ask(_ id: UInt64, _ options: FindOptions, isMaking: Bool, _ context: inout Sleepable)
        -> Answer<Handle, User>
    borrowing func beginLastUse(_ vnode: borrowing Handle, _ context: inout Sleepable) -> Bool
    borrowing func claimCached(_ vnode: borrowing Handle, _ context: inout Sleepable) -> Bool
    borrowing func enterSecond(_ context: inout Sleepable)
    borrowing func tryEnterSecond(_ context: inout Sleepable) -> Bool
    borrowing func leaveSecond(_ context: inout Sleepable)
    borrowing func refuseNewVnodes(_ context: inout Sleepable)
}

extension LifeWorld where Self: ~Copyable {
    borrowing func ask(_ id: UInt64, _ options: FindOptions, isMaking: Bool, _ context: inout Sleepable)
        -> Answer<Handle, User> { kernelAsk(id, options, isMaking: isMaking, &context) }
    borrowing func beginLastUse(_ vnode: borrowing Handle, _ context: inout Sleepable) -> Bool {
        kernelBeginLastUse(vnode, &context)
    }
    borrowing func claimCached(_ vnode: borrowing Handle, _ context: inout Sleepable) -> Bool {
        kernelClaimCached(vnode, &context)
    }
    borrowing func enterSecond(_ context: inout Sleepable) { kernelEnterSecond(&context) }
    borrowing func tryEnterSecond(_ context: inout Sleepable) -> Bool { kernelTryEnterSecond(&context) }
    borrowing func leaveSecond(_ context: inout Sleepable) { kernelLeaveSecond(&context) }
    borrowing func refuseNewVnodes(_ context: inout Sleepable) { kernelRefuseNewVnodes(&context) }
}

extension LifeWorld where Self: ~Copyable {
    borrowing func inNames<R: ~Copyable>(
        _ context: inout Sleepable, _ body: (inout NamesLock.Value, inout Spinning) -> R
    ) -> R {
        withNames { lock in underLock(lock, &context, body) }
    }

    borrowing func awaitNames<R: ~Copyable>(
        _ context: inout Sleepable, _ body: (inout NamesLock.Value, inout Spinning) -> R?
    ) -> R {
        let world = threads
        return withNames { lock in waitUnder(lock, world, &context, "vnode", body) }
    }

    // MARK: Finding one by number

    /// The first step of `vnode` and `make`: what the table has for the number. It waits
    /// while somebody makes or reclaims one, and then looks again.
    borrowing func kernelAsk(_ id: UInt64, _ options: FindOptions, isMaking: Bool, _ context: inout Sleepable)
        -> Answer<Handle, User> {
        return awaitNames(&context) { names, spinning -> Answer<Handle, User>? in
            guard let vnode = names.find(id, &spinning) else {
                if names.isRefusing && !options.contains(.neededToFinish) { return .refused }
                return .absent
            }
            switch names.stage(of: vnode, &spinning) {
            case .making, .reclaiming:
                return options.contains(.doNotWait) ? .busy : nil
            case .active, .cached:
                if isMaking { return .old(vnode) }
                names.setStage(.active, of: vnode, &spinning)
                return .found(names.addUse(of: vnode, &spinning))
            case .dead:
                return .dead
            }
        }
    }

    /// An answer that cannot be: the table has a dead vnode. A model goes on to here.
    borrowing func broken() -> Refusal {
        fault("a dead vnode in a table")
        return .errno(.EBUSY)
    }

    /// The vnode of a number, made by `fill` if there is none. `EBUSY` during a forced
    /// unmount.
    borrowing func find(
        _ id: UInt64, _ options: FindOptions, _ context: inout Sleepable,
        fill: (borrowing Handle, inout Sleepable) throws(Refusal) -> Void,
        use: (consuming Handle) -> User
    ) throws(Refusal) -> User {
        while true {
            switch ask(id, options, isMaking: false, &context) {
            case .found(let user): return user
            case .busy: throw .errno(.EWOULDBLOCK)
            case .refused: throw .errno(.EBUSY)
            case .old: throw broken()
            case .dead: throw broken()
            case .absent:
                if let new = try enterNew(id, options, &context) {
                    try complete(new, &context, fill)
                    return use(new)
                }
            }
        }
    }

    /// A vnode for a new file, which nobody else finds before `fill` has returned. An old one
    /// with the number, whose `lastUse` said *reclaim*, is killed first.
    borrowing func make(
        _ id: UInt64, _ context: inout Sleepable,
        fill: (borrowing Handle, inout Sleepable) throws(Refusal) -> Void,
        use: (consuming Handle) -> User
    ) throws(Refusal) -> User {
        while true {
            switch ask(id, .none, isMaking: true, &context) {
            case .old(let old): killCondemned(old, &context)
            case .refused: throw .errno(.EBUSY)
            case .found: throw broken()
            case .busy: throw broken()
            case .dead: throw broken()
            case .absent:
                if let new = try enterNew(id, .none, &context) {
                    try complete(new, &context, fill)
                    return use(new)
                }
            }
        }
    }

    /// Enters a new vnode as *making*. Nil when somebody else was faster.
    borrowing func enterNew(_ id: UInt64, _ options: FindOptions, _ context: inout Sleepable) throws(Refusal) -> Handle? {
        let new = try newVnode(id, &context)
        let entered: UInt8 = inNames(&context) { names, spinning in
            switch names.find(id, &spinning) {
            case .some: return 1
            case .none: break
            }
            if names.isRefusing && !options.contains(.neededToFinish) { return 2 }
            names.setStage(.making, of: new, &spinning)
            names.enter(new, &spinning)
            return 0
        }
        if entered == 2 { throw .errno(.EBUSY) }
        if entered == 1 { return nil }
        return new
    }

    /// Makes what is *making* active, or takes it out again.
    borrowing func complete(
        _ new: borrowing Handle, _ context: inout Sleepable,
        _ fill: (borrowing Handle, inout Sleepable) throws(Refusal) -> Void
    ) throws(Refusal) {
        let world = threads
        do throws(Refusal) {
            try fill(new, &context)
        } catch {
            inNames(&context) { names, spinning in
                _ = names.giveBackUse(of: new, &spinning)
                names.setStage(.dead, of: new, &spinning)
                names.remove(new, &spinning)
                names.waiters.wakeAll(world, &spinning)
            }
            throw error
        }
        inNames(&context) { names, spinning in
            names.setStage(.active, of: new, &spinning)
            names.waiters.wakeAll(world, &spinning)
        }
    }

    /// For `make`, which found the number taken. A `lastUse` may be under way, and it is the
    /// vnode's lock that says when it has decided.
    borrowing func killCondemned(_ old: borrowing Handle, _ context: inout Sleepable) {
        _ = locked(old, waits: true, asks: false, &context) { _, _ in false }
        let isWrong = inNames(&context) { names, spinning in
            switch names.stage(of: old, &spinning) {
            case .active, .cached: !names.isCondemned(old, &spinning)
            default: false
            }
        }
        if isWrong { return fault("two vnodes for one number") }
        kill(old, &context)
    }

    // MARK: The last use

    /// Step 1. False: the use has been given back, and there is nothing else to do.
    borrowing func kernelBeginLastUse(_ vnode: borrowing Handle, _ context: inout Sleepable) -> Bool {
        inNames(&context) { names, spinning in
            switch names.stage(of: vnode, &spinning) {
            case .reclaiming, .dead:
                _ = names.giveBackUse(of: vnode, &spinning)
                return false
            default: break
            }
            // The others give their uses back without this lock, so to look at the count and
            // then take one off would not do.
            if names.giveBackUnlessLast(of: vnode, &spinning) { return false }
            // Only after the newest count is what the others left to be written sure to be
            // seen.
            _ = names.uses(of: vnode)
            if names.isLastUseDue(vnode) { return true }
            _ = names.giveBackUse(of: vnode, &spinning)
            names.setStage(.cached, of: vnode, &spinning)
            return false
        }
    }

    /// Step 3, with the vnode still locked.
    borrowing func decideLastUse(_ vnode: borrowing Handle, _ result: LastUseResult, _ context: inout Sleepable) -> Verdict {
        inNames(&context) { names, spinning in
            switch names.stage(of: vnode, &spinning) {
            case .reclaiming, .dead:
                // A `kill` waits for the lock, or has been here, and does the rest.
                _ = names.giveBackUse(of: vnode, &spinning)
                return .done
            default: break
            }
            switch result {
            case .reclaim:
                if names.giveBackUnlessLast(of: vnode, &spinning) {
                    names.condemn(vnode, &spinning)
                    return .done
                }
                _ = names.giveBackUse(of: vnode, &spinning)
                names.setStage(.reclaiming, of: vnode, &spinning)
                return .reclaim
            case .failed:
                // It would only fail again.
                if !names.giveBackUnlessLast(of: vnode, &spinning) {
                    _ = names.giveBackUse(of: vnode, &spinning)
                    names.setStage(.cached, of: vnode, &spinning)
                }
                return .done
            case .keep, .notAsked:
                return names.giveBackUnlessLast(of: vnode, &spinning) ? .done : .again
            }
        }
    }

    /// The use that is given back still counts. `lastUse` runs, if it is due, with the use
    /// kept, so that the count and the stage change in one step.
    borrowing func giveBackLast(_ vnode: consuming Handle, _ how: Ending, _ context: inout Sleepable) {
        var times = 0
        while true {
            if !beginLastUse(vnode, &context) { return }
            if how == .here && mustPutOff() { return putOff(vnode, &context) }
            if how == .unmounting {
                enterSecond(&context)
            } else if !tryEnterSecond(&context) {
                return putOff(vnode, &context)
            }
            var verdict = Verdict.done
            let looked = locked(vnode, waits: how != .ender, asks: true, &context) { result, context in
                verdict = decideLastUse(vnode, result, &context)
                return verdict == .reclaim
            }
            if verdict == .reclaim { gone(vnode, &context) }
            if case .again(let work) = looked { beforeRetry(work, &context) }
            leaveSecond(&context)
            switch looked {
            case .busy: return putOff(vnode, &context)
            case .again:
                if how == .ender { return putOff(vnode, &context) }
            case .done:
                if verdict != .again { return }
            }
            times += 1
            if times == 100 { warn("a last use is not done after 100 tries") }
        }
    }

    /// Onto the list of the vnode ender, unless there is no node left to do anything with.
    /// One step, so nothing is put on the list after unmounting has killed all vnodes.
    borrowing func putOff(_ vnode: borrowing Handle, _ context: inout Sleepable) {
        let world = threads
        let isListed = inNames(&context) { names, spinning in
            switch names.stage(of: vnode, &spinning) {
            case .reclaiming, .dead:
                _ = names.giveBackUse(of: vnode, &spinning)
                return false
            default:
                names.putOff(vnode, &spinning)
                names.waiters.wakeAll(world, &spinning)
                return true
            }
        }
        if isListed { notePutOff(&context) }
    }

    /// Tries each that is on the list now, once.
    borrowing func endPutOff(_ how: Ending, _ context: inout Sleepable) {
        let world = threads
        var left = inNames(&context) { names, _ in names.putOffCount }
        while left > 0 {
            left -= 1
            let taken: Handle? = inNames(&context) { names, spinning in
                guard let vnode = names.takePutOff(&spinning) else { return nil }
                names.inProgress += 1
                return vnode
            }
            guard let vnode = taken else { return }
            giveBackLast(vnode, how, &context)
            inNames(&context) { names, spinning in
                names.inProgress -= 1
                names.waiters.wakeAll(world, &spinning)
            }
        }
    }

    /// Returns when nothing is on the list and nothing taken off it is in progress.
    borrowing func finishPutOff(_ context: inout Sleepable) {
        while true {
            endPutOff(.unmounting, &context)
            let isDone: Bool = awaitNames(&context) { names, _ in
                names.inProgress == 0 ? names.putOffCount == 0 : nil
            }
            if isDone { return }
        }
    }

    // MARK: Death

    /// Under its lock the last of a vnode is done. The caller has made it *reclaiming*.
    borrowing func endClaimed(_ vnode: borrowing Handle, asks: Bool, _ context: inout Sleepable) {
        var times = 0
        while true {
            let looked = locked(vnode, waits: true, asks: asks, &context) { _, _ in true }
            guard case .again(let work) = looked else { break }
            beforeRetry(work, &context)
            times += 1
            if times == 100 { warn("a kill is not done after 100 tries") }
        }
        gone(vnode, &context)
    }

    /// *Dead*, out of the table, and those who wait for it look again.
    borrowing func gone(_ vnode: borrowing Handle, _ context: inout Sleepable) {
        let world = threads
        inNames(&context) { names, spinning in
            names.setStage(.dead, of: vnode, &spinning)
            names.remove(vnode, &spinning)
            names.waiters.wakeAll(world, &spinning)
        }
    }

    /// For a forced unmount and `revoke`: the node goes, whatever uses there are. Returns when
    /// the vnode is dead. The caller holds no vnode, or only the parent of one that has no
    /// name left.
    borrowing func kill(_ vnode: borrowing Handle, _ context: inout Sleepable) {
        enterSecond(&context)
        // 0: dead already. 1: ours, without `lastUse`. 2: ours, with it.
        let claim: UInt8 = awaitNames(&context) { names, spinning -> UInt8? in
            switch names.stage(of: vnode, &spinning) {
            case .making, .reclaiming: return nil
            case .dead: return 0
            case .active, .cached:
                let asks = names.uses(of: vnode) != 0 || names.isLastUseDue(vnode)
                names.setStage(.reclaiming, of: vnode, &spinning)
                return asks ? 2 : 1
            }
        }
        if claim != 0 { endClaimed(vnode, asks: claim == 2, &context) }
        leaveSecond(&context)
    }

    borrowing func kernelClaimCached(_ vnode: borrowing Handle, _ context: inout Sleepable) -> Bool {
        inNames(&context) { names, spinning in
            if names.stage(of: vnode, &spinning) != .cached || names.uses(of: vnode) != 0 { return false }
            names.setStage(.reclaiming, of: vnode, &spinning)
            return true
        }
    }

    /// Throws away one that nobody uses, as who needs the memory does. False if it is used.
    @discardableResult
    borrowing func reclaimCached(_ vnode: borrowing Handle, _ context: inout Sleepable) -> Bool {
        enterSecond(&context)
        let isOurs = claimCached(vnode, &context)
        if isOurs { endClaimed(vnode, asks: false, &context) }
        leaveSecond(&context)
        return isOurs
    }

    // MARK: All of them

    /// A use of the next one that is active or cached.
    borrowing func nextUser(_ cursor: inout TableCursor, _ context: inout Sleepable) -> User? {
        inNames(&context) { names, spinning -> User? in
            while let vnode = names.next(&cursor, &spinning) {
                switch names.stage(of: vnode, &spinning) {
                case .active, .cached:
                    names.setStage(.active, of: vnode, &spinning)
                    return names.addUse(of: vnode, &spinning)
                default: continue
                }
            }
            return nil
        }
    }

    // MARK: Unmounting

    borrowing func kernelRefuseNewVnodes(_ context: inout Sleepable) {
        inNames(&context) { names, _ in names.isRefusing = true }
    }

    /// False when a vnode is in use. Otherwise nobody is left who could ask for one, and the
    /// table refuses all the same.
    borrowing func refuseIfIdle(_ context: inout Sleepable) -> Bool {
        inNames(&context) { names, spinning in
            var cursor = TableCursor()
            while let vnode = names.next(&cursor, &spinning) {
                if names.stage(of: vnode, &spinning) == .making || names.uses(of: vnode) != 0 { return false }
            }
            names.isRefusing = true
            return true
        }
    }

    /// Kills every vnode, and waits for those that are being made or reclaimed.
    borrowing func killAll(_ context: inout Sleepable) {
        var isEmpty = false
        while !isEmpty {
            isEmpty = true
            var cursor = TableCursor()
            while true {
                let next: Handle? = inNames(&context) { names, spinning in names.next(&cursor, &spinning) }
                guard let vnode = next else { break }
                isEmpty = false
                kill(vnode, &context)
            }
        }
    }

    /// Whoever calls holds the list of mounts, and no vnode. `EBUSY` without `isForced` when a
    /// vnode is in use, and then all goes on as before.
    borrowing func unmount(isForced: Bool, _ context: inout Sleepable) throws(Errno) {
        closeCrossings(&context)
        finishDroppedUses(&context)
        finishPutOff(&context)
        if !isForced && !refuseIfIdle(&context) {
            openCrossings(isGone: false, &context)
            throw .EBUSY
        }
        suspendWrites(&context)
        refuseNewVnodes(&context)
        killAll(&context)
        // Those that were put off meanwhile.
        finishPutOff(&context)
        unmountFilesystem(&context)
        uncover(&context)
        openCrossings(isGone: true, &context)
        // Whoever waits to change something finds its vnode dead.
        resumeWrites(&context)
    }
}
