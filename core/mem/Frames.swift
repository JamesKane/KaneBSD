// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// What a block of frames is used for. A page table's and a CPU area's are zeroed.
public enum FrameUse: UInt8, Sendable { case pageTable, stack, cpuArea, mapping, slab, cached }

/// 4 KiB << `order` of physical memory, aligned to its size. Whoever has this value owns it.
/// `@frozen` lets `leak` drop it without its `deinit`.
@frozen public struct FrameBlock: ~Copyable {
    /// 16 MiB.
    public static var largestOrder: UInt8 { 12 }

    public let first: Address<Physical>
    public let order: UInt8

    /// Of a block that `leak` gave, and that nobody else will adopt.
    @unsafe @inline(__always) public init(adopting first: Address<Physical>, order: UInt8) {
        self.first = first
        self.order = order
    }

    deinit { releaseFrames(first, order: order) }

    /// The block now belongs to whoever writes the address down, as in a page table.
    public consuming func leak() -> Address<Physical> {
        let first = first
        discard self
        return first
    }
}

/// Throws `ENOMEM`. Never waits. Any code may call it that holds no lock of rank `frames` or later.
public func allocateFrames(order: UInt8, _ use: FrameUse) throws(Errno) -> FrameBlock {
    // The buddy lists come here.
    throw .ENOMEM
}

private func releaseFrames(_ first: Address<Physical>, order: UInt8) {
    panic("frame \(first) given back, and there are no lists yet")
}
