// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// Whole pages, by number: `first` and the `count - 1` after it. Never empty, and the end
/// does not overflow. Not `PageRange`, which `Arch` has for addresses.
public struct PageSpan: Equatable, BitwiseCopyable, Sendable {
    public let first: UInt64
    public let count: UInt64

    public init(first: UInt64, count: UInt64) {
        guard count > 0, !first.addingReportingOverflow(count).overflow else {
            panic("page span: \(count) pages from \(hex: first)")
        }
        self.first = first
        self.count = count
    }

    public init(first: UInt64, end: UInt64) {
        guard end > first else { panic("page span: from \(hex: first) up to \(hex: end)") }
        self.first = first
        count = end - first
    }

    /// The first page after it.
    public var end: UInt64 { first + count }
    public func contains(_ page: UInt64) -> Bool { page >= first && page < end }

    /// Nil when they have no page in common.
    public func intersection(_ other: PageSpan) -> PageSpan? {
        let from = max(first, other.first), to = min(end, other.end)
        return from < to ? PageSpan(first: from, end: to) : nil
    }
}
