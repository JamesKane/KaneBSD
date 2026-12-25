// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation
import Maps

// Page faults (docs/lld/address-spaces.md, A fault).

/// Why a fault could not be served. A trap makes a signal of it (`process-lifecycle`), with
/// stock's signal and code on each ISA: `notMapped` is what stock calls an invalid address,
/// `forbidden` a protection failure, `noPage` an object that cannot supply the page, and
/// `noMemory` a resource shortage.
public enum FaultRefusal: Error, Sendable {
    /// Nothing is mapped there.
    case notMapped
    /// The mapping does not allow that access, or it is a guard, or a stack may not grow
    /// there.
    case forbidden
    /// The object has no such page: it lies beyond the end of the file, or the file is gone.
    case noPage
    /// There is no memory, and the caller is ending, so it does not wait for some.
    case noMemory
    /// The kernel could not do it for another reason.
    case failed
}

/// What one go at a fault ended in.
private enum FaultStep<W: FaultWorld>: ~Copyable {
    /// The page is entered, or the frame is held for the caller.
    case done(UInt32)
    /// The map is wanted exclusively: for a stack to grow, or for an object or a shadow.
    case grow, prepare
    /// Somebody else has the page.
    case wait(PageWait<W>)
}

/// What a fault reads of an entry.
private struct Found: BitwiseCopyable {
    let pages: PageSpan
    let kind: AreaKind
    let protection: Protection
    let needsCopy: Bool
    let hasObject: Bool
    let offset: UInt64
}

extension ProgramSpace where Self: ~Copyable {
    /// Serves a fault at `page` (A fault, steps 1 to 8), waiting for what it must with nothing
    /// held. A `holding` fault is for somebody else, and for the kernel's own use of the page:
    /// nothing is entered, and the frame is returned with a hold, which the caller gives back
    /// with `releaseHeld`. `grows`: a stack may grow to the page.
    @discardableResult
    public borrowing func fault(
        _ page: UInt64, _ wanted: PageFault.Wanted, holding: Bool, grows: Bool, _ context: inout Sleepable
    ) throws(FaultRefusal) -> UInt32 {
        var waits: UInt64 = 0
        while true {
            do throws(FaultRefusal) {
                return try serve(page, wanted, holding: holding, grows: grows, &context)
            } catch {
                // Everything is given back: it waits, and begins again.
                if error != .noMemory || !world.waitForMemory(&waits, &context) { throw error }
            }
        }
    }

    private borrowing func serve(
        _ page: UInt64, _ wanted: PageFault.Wanted, holding: Bool, grows: Bool, _ context: inout Sleepable
    ) throws(FaultRefusal) -> UInt32 {
        while true {
            let step: FaultStep<World> = try withShared(&context) { map, context throws(FaultRefusal) in
                try attempt(map, page, wanted, holding: holding, grows: grows, &context)
            }
            switch consume step {
            case .done(let frame): return frame
            case .grow: try grow(page, &context)
            case .prepare: try prepare(page, wanted, &context)
            case .wait(let busy): busy.wait(&context)
            }
        }
    }

    /// Step 1: what is at the page, if it allows the access.
    private borrowing func look(
        _ map: borrowing ProgramMap<World>, _ page: UInt64, _ wanted: PageFault.Wanted, grows: Bool
    ) throws(FaultRefusal) -> Found {
        if page < map.layout.first || page >= map.layout.end { throw .notMapped }
        let entry = map.areas.withEntry(at: page) { pages, area in
            Found(pages: pages, kind: area.kind, protection: area.protection, needsCopy: area.needsCopy,
                  hasObject: area.hasObject, offset: area.offset)
        }
        guard let found = entry else { throw .notMapped }
        if found.kind == .guardPages || found.kind == .stackGap && !grows { throw .forbidden }
        if found.kind != .stackGap {
            let needed: Protection = switch wanted {
            case .read: .read
            case .write: .write
            case .execute: .execute
            }
            if !found.protection.contains(needed) { throw .forbidden }
        }
        return found
    }

    /// Step 2.
    private borrowing func prepare(
        _ page: UInt64, _ wanted: PageFault.Wanted, _ context: inout Sleepable
    ) throws(FaultRefusal) {
        try withExclusive(&context) { map, context throws(FaultRefusal) in
            // Looked at again: the map was given back.
            let found = try look(map, page, wanted, grows: true)
            if found.kind == .stackGap { return }
            let isCopy = wanted == .write && found.needsCopy
            if found.hasObject && !isCopy { return }
            _ = try map.areas.updateEntry(at: page) { pages, area throws(FaultRefusal) in
                do throws(Errno) {
                    if !area.hasObject {
                        let new = try world.makeObject(pages: pages.count)
                        setSoleView(new, &context)
                        area.setObject(new, offset: 0)
                        area.needsCopy = false
                        return
                    }
                    let object = area.object
                    let isAlone = world[object].withLock(&context) { state, spinning in
                        // Planted otherwise: an object is this entry's if the map names it once.
                        state.kind == .anonymous && (world.hasOneUse(object, &spinning) || !world.reusesOnlyOneUse())
                    }
                    if isAlone {
                        // Nobody else names it, so what it holds is this entry's own.
                        world[object].withLock(&context) { state, _ in state.setSoleView(true) }
                    } else {
                        let shadow = try world.makeShadow(
                            of: area.shareUse(), offset: area.offset, pages: pages.count, &context)
                        setSoleView(shadow, &context)
                        let old = area.takeUse()!
                        area.setObject(shadow, offset: 0)
                        world.end(old, &context)
                        world.shortenChain(behind: area.shareUse(), &context)
                    }
                    area.needsCopy = false
                } catch {
                    throw .noMemory
                }
            }
        }
    }

    /// Only this entry is to name a new object.
    private borrowing func setSoleView(_ use: borrowing World.ObjectUse, _ context: inout Sleepable) {
        world[world.object(use)].withLock(&context) { state, _ in state.setSoleView(true) }
    }

    private borrowing func grow(_ page: UInt64, _ context: inout Sleepable) throws(FaultRefusal) {
        var spares: SpareNodes<MapArea<World>>
        do throws(Errno) { spares = try SpareNodes<MapArea<World>>(3) } catch { throw .noMemory }
        let isGrown = withExclusive(&context) { map, _ in map.grow(to: page, &spares) }
        if !isGrown { throw .forbidden }
    }

    /// Steps 1 and 3 to 8, with the map held shared.
    private borrowing func attempt(
        _ map: borrowing ProgramMap<World>, _ page: UInt64, _ wanted: PageFault.Wanted, holding: Bool, grows: Bool,
        _ context: inout Sleepable
    ) throws(FaultRefusal) -> FaultStep<World> {
        let found = try look(map, page, wanted, grows: grows)
        if found.kind == .stackGap { return .grow }
        if !found.hasObject || wanted == .write && found.needsCopy { return .prepare }
        let use = map.areas.withEntry(at: page) { _, area in area.shareUse() }!
        world.beforeWalk(&context)

        var walk = PageWalk(world, use, page: found.offset + (page - found.pages.first))
        looking: while true {
            let look: PageLook
            do throws(Errno) { look = try walk.look(&context) } catch { throw .noMemory }
            switch look {
            case .resident: break looking
            case .claimed, .down: continue
            case .busy: return .wait(walk.giveUpToWait())
            // A page of zeros in the first object, or in a file's where it has a hole.
            case .zero, .file:
                _ = try put(&walk, copying: nil, &context)
                break looking
            case .refused: throw .noPage
            }
        }

        // What may be run or written can be read, and a page is writable only once it has been
        // written: the next step then knows that it need not look for writers.
        var rights = found.protection.union(.read)
        if wanted != .write { rights = rights.intersection(.read.union(.execute)) }

        if let frame = walk.frame {
            if holding { return .done(hold(frame, page, writing: wanted == .write, &context)) }
            try enter(page, frame, rights, &context)
            return .done(frame)
        }
        let below = walk.frameBelow!
        if wanted == .write {
            // Replacing a page: if others see the first object, they see the old page through
            // it, and must come to see the new one.
            if world.removesOtherMappings(soleView: walk.isSoleView(&context)) {
                world.removeMappings(below, &context)
            }
            let frame = try put(&walk, copying: below, &context)
            if holding { return .done(hold(frame, page, writing: true, &context)) }
            do throws(FaultRefusal) {
                try enter(page, frame, rights, &context)
            } catch {
                // The old page must not stay mapped where the new one is the page.
                world.removeOthers(tables, page: page, than: frame, &context)
                throw error
            }
            return .done(frame)
        }
        if holding { return .done(hold(below, page, writing: false, &context)) }

        // Step 7 from below, in two halves: a writer through another chain that takes the
        // mappings of the frame away must find this one, or we must see its page above.
        if !world.keepsClaimToEnter() { walk.giveUpFirstClaim(&context) }
        do throws(Errno) {
            let entered = try world.enter(
                tables, page: page, frame: below, rights, .normal, replacing: true, valid: !world.looksAgain(), &context)
            if case .notValid(let number) = entered {
                let isNewest = walk.isStillEmptyAbove(&context)
                try world.settle(tables, page: page, frame: below, rights, .normal, number: number,
                                 isNewest: isNewest, &context)
            }
        } catch {
            throw .noMemory
        }
        return .done(below)
    }

    /// A new frame becomes the page where the walk has its claim.
    private borrowing func put(
        _ walk: inout PageWalk<World>, copying old: UInt32?, _ context: inout Sleepable
    ) throws(FaultRefusal) -> UInt32 {
        let frame: UInt32
        do throws(Errno) { frame = try world.takeFrame() } catch { throw .noMemory }
        if let old { world.copy(old, to: frame) } else { world.zero(frame) }
        if walk.put(frame, &context) { return frame }
        world.freeFrame(frame)
        throw .noPage
    }

    private borrowing func enter(
        _ page: UInt64, _ frame: UInt32, _ rights: Protection, _ context: inout Sleepable
    ) throws(FaultRefusal) {
        do throws(Errno) {
            _ = try world.enter(tables, page: page, frame: frame, rights, .normal, replacing: true, &context)
        } catch {
            throw .noMemory
        }
    }

    /// Holds a frame for the caller, who has a reader or a claim of its slot. For a write,
    /// this space no longer shows another frame at the page.
    private borrowing func hold(_ frame: UInt32, _ page: UInt64, writing: Bool, _ context: inout Sleepable) -> UInt32 {
        if writing { world.removeOthers(tables, page: page, than: frame, &context) }
        if world.holdsFrames() {
            world.withMappingList(frame, &context) { _ in world.addHold(frame) }
        }
        return frame
    }
}
