// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// Chains get shorter when an object is the backing of one shadow and of nothing else: its
// count of uses is 1 (docs/lld/address-spaces.md, Copy-on-write).

extension ObjectWorld {
    /// How many pages of the backing are looked at in one go.
    static var collapseBatch: Int { 64 }

    /// Moves pages of the backing of `front` into it, and takes the backing out of the
    /// chain once it is empty, if its one use is `front`'s. The caller has a use of `front`
    /// and none of its backing, and holds no spin lock.
    public func collapse<C: Context & ~Copyable>(_ front: ObjectRef, _ context: inout C) {
        var removed: ObjectUse? = nil
        self[front].withLock(&context) { state, spinning in
            let back = state.backingObject
            if back == .none { return }
            self[back].withLock(&spinning) { backState, spinning in
                // Seen under both locks: a walker takes its use under the front's. So there
                // is no walker, reader or claim in the back, and none can come.
                if backState.kind != .anonymous || !hasOneUse(back, &spinning) { return }
                movePages(&state, front, &backState, &spinning)
                removed = splice(&state, &backState)
            }
        }
        // Dropped here, after the locks: the ender ends the empty object.
        _ = consume removed
    }

    /// Step 2. Both locks are held.
    func movePages(
        _ front: inout ObjectState<Self>, _ frontObject: ObjectRef, _ back: inout ObjectState<Self>,
        _ context: inout Spinning
    ) {
        var cursor: UInt64 = 0
        var tried = 0
        while tried < Self.collapseBatch, let page = back.nextPage(from: cursor, before: .max) {
            cursor = page + 1
            tried += 1
            if page >= front.offset && page - front.offset < front.pages {
                let target = page - front.offset
                switch front.slot(target).state {
                case .empty:
                    do throws(Errno) {
                        try front.move(to: target, from: &back, page, &context)
                    } catch {
                        return
                    }
                    if case .resident(let frame, _) = front.slot(target).state { move(frame, to: frontObject, page: target) }
                    continue
                // Somebody decides what it will be, or takes it out: another time.
                case .claimed, .leaving: continue
                // The front has its own.
                case .resident: break
                }
            }
            let frame = back.change(page, &context) { slot in
                _ = slot.leave()
                return slot.remove()
            }
            if leave(frame) { freeFrame(frame) }
        }
    }

    /// Step 3: the front's backing becomes the back's own, if the back is empty. Returns the
    /// front's use of the back.
    func splice(_ front: inout ObjectState<Self>, _ back: inout ObjectState<Self>) -> ObjectUse? {
        if back.nextPage(from: 0, before: .max) != nil { return nil }
        // A front that sticks out past the back sees zeros there. Without the back it would
        // see what is behind it.
        if back.hasBacking && (front.pages > back.pages || front.offset > back.pages - front.pages) { return nil }
        let old = front.takeBacking()
        let offset = front.offset + back.offset
        if let next = back.takeBacking() { front.setBacking(next, offset: offset) }
        return old
    }
}
