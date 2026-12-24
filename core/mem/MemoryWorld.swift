// SPDX-License-Identifier: BSD-2-Clause
import Arch

/// A place for the addresses of free items: a count, and up to 62 of them. In the kernel it
/// is the address of 512 bytes, and in the checker a number.
public struct Magazine: Equatable, Sendable {
    public static var capacity: Int { 62 }
    public let rawValue: UInt64
    @inline(__always) public init(_ rawValue: UInt64) { self.rawValue = rawValue }
    /// No magazine.
    public static var none: Magazine { Magazine(0) }
}

/// What the allocator and the shoot-down need of their world beside `World`.
public protocol MemoryWorld: World {
    /// Makes this CPU forget what it has cached of the range.
    func invalidateHere(_ range: PageRange)
    /// The same for everything, global entries too.
    func invalidateHere()
    /// How the others are made to forget. The checker has both.
    var remoteInvalidation: RemoteInvalidation { get }
    /// Only where that is `.direct`. It is done when this returns.
    func invalidateOthers(_ range: PageRange, _ cpus: CpuSet)

    /// The words of a magazine, which are plain: 0 is the count, and the items follow it.
    func load(_ magazine: Magazine, _ word: Int) -> UInt64
    func store(_ magazine: Magazine, _ word: Int, _ value: UInt64)
}
