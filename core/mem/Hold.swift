// SPDX-License-Identifier: BSD-2-Clause
import Arch
import KernelFoundation

// A program's pages, held for I/O (docs/lld/syscall-path.md, Memory of the program). They
// are faulted in and held before a vnode's lock is taken, and then written or read through
// the kernel's own mapping, so that no fault happens under that lock.

/// Frames of a program's pages that stay until this goes, whatever the program does to its
/// map meanwhile. Stock does the same: what is written to a page that was unmapped is lost.
public struct HeldPages<W: FaultWorld>: ~Copyable {
    /// As many pages as one holds.
    public static var limit: Int { 16 }

    let world: W
    private var frames = InlineArray<16, UInt32>(repeating: 0)
    public private(set) var pages = 0
    /// Where in the first page the range begins.
    public let offset: Int
    /// How many bytes of the range are held, from its beginning. Less than was asked: a page
    /// could not be held, or the range is longer than 16 pages.
    public private(set) var count = 0
    private let isWritten: Bool

    init(_ world: W, offset: Int, isWritten: Bool) {
        self.world = world
        self.offset = offset
        self.isWritten = isWritten
    }

    public func frame(_ index: Int) -> UInt32 {
        precondition(index < pages, "a held page that is not held")
        return frames[index]
    }

    mutating func add(_ frame: UInt32, bytes: Int) {
        frames[pages] = frame
        pages += 1
        count += bytes
    }

    deinit {
        for index in 0..<pages {
            let frame = frames[index]
            world.masked { masked in world.releaseHeld(frame, written: isWritten, &masked) }
        }
    }
}

extension ProgramSpace where Self: ~Copyable {
    /// Faults in and holds the pages of `length` bytes from `address`, as many as it can. It
    /// does not fail: what it cannot hold is `EFAULT` when the data reaches there. `grows`: a
    /// stack may grow to them, which is so for the running thread's own space.
    public borrowing func hold(
        _ address: UInt64, count length: Int, _ wanted: PageFault.Wanted, grows: Bool, _ context: inout Sleepable
    ) -> HeldPages<World> {
        var held = HeldPages(world, offset: Int(address & 4095), isWritten: wanted == .write)
        while held.count < length && held.pages < HeldPages<World>.limit {
            let (at, overflow) = address.addingReportingOverflow(UInt64(held.count))
            if overflow { break }
            let frame: UInt32
            do throws(FaultRefusal) {
                frame = try fault(at >> 12, wanted, holding: true, grows: grows, &context)
            } catch {
                break
            }
            held.add(frame, bytes: min(4096 - Int(at & 4095), length - held.count))
        }
        return held
    }
}
