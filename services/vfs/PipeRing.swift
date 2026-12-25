// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// The bytes of one direction of a pipe: a ring of pages. Where reading and writing stand is
// in `PipeState`; this only finds the bytes, and the host's tests run it.

public struct PipeRing: ~Copyable {
    public static var pageBytes: Int { 4096 }
    typealias Page = InlineArray<4096, UInt8>

    private var pages: Table<Page>

    /// How many bytes it holds.
    public var capacity: Int { pages.capacity * Self.pageBytes }

    /// `ENOMEM`.
    public init(pages count: Int) throws(Errno) {
        var pages: Table<Page> = try Table(capacity: count)
        for _ in 0..<count { try Self.addPage(&pages) }
        self.pages = pages
    }

    /// A page is large for a kernel stack, so no caller's frame has one.
    @inline(never) private static func addPage(_ pages: inout Table<Page>) throws(Errno) {
        try pages.append(Page(repeating: 0))
    }

    /// Lends the bytes from `position`, which wraps at the end of the ring, as many as lie
    /// together and at most `limit`. Returns what `body` does.
    public mutating func withRun(_ position: Int, _ limit: Int, _ body: (inout MutableRawSpan) -> Int) -> Int {
        let at = position % capacity
        let page = at / Self.pageBytes, offset = at % Self.pageBytes
        let count = min(limit, Self.pageBytes - offset)
        var elements = pages[page].mutableSpan
        var bytes = elements.mutableBytes
        var part = bytes._mutatingExtracting(offset..<offset + count)
        return body(&part)
    }
}
