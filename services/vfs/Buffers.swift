// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// Where in a program's memory a `read` or a `write` moves its data: one range, or the list of
/// `readv` and its sisters.
public struct Buffers: ~Copyable {
    private var one: UserRange? = nil
    private var list: Table<UserRange>? = nil
    public private(set) var count = 0
    /// The bytes of all of them.
    public private(set) var total = 0

    /// Stock's `IOSIZE_MAX`, which for a 64-bit program is `SSIZE_MAX`: no call moves more.
    public static var most: Int { Int.max }

    /// `EINVAL` when it is longer than a call may move.
    public init(_ range: UserRange) throws(Errno) {
        if range.count > Self.most { throw .EINVAL }
        (one, count, total) = (range, 1, range.count)
    }

    /// An empty list with room for `capacity` ranges. `ENOMEM`.
    public init(capacity: Int) throws(Errno) { list = try Table(capacity: capacity) }

    /// `EINVAL` when together they are longer than a call may move.
    public mutating func append(_ range: UserRange) throws(Errno) {
        let (sum, overflow) = total.addingReportingOverflow(range.count)
        if overflow || sum > Self.most { throw .EINVAL }
        guard list != nil else { panic("a range is added to a buffer that is no list") }
        try list!.append(range)
        (count, total) = (count + 1, sum)
    }

    public subscript(index: Int) -> UserRange {
        switch list {
        case .some(let list): return list[index]
        case .none: return one!
        }
    }
}
