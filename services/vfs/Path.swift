// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// A path taken apart (docs/lld/vnode-layer.md, Along a path). The text stands at the end of a
// buffer, so that the text of a symbolic link goes in front of what is left without moving it.
// Nothing here looks at a file, so the tests on the build machine run it.

/// Stock's `MAXPATHLEN`: a path and its zero.
public let longestPath = 1024

typealias PathBuffer = InlineArray<1024, UInt8>

/// A name that is kept, apart from the path that it was in.
struct NameBytes: BitwiseCopyable {
    var bytes = InlineArray<255, UInt8>(repeating: 0)
    var count = 0

    init() {}

    var name: Name {
        @_lifetime(borrow self) borrowing get { Name(checked: bytes.span.bytes.extracting(0..<count)) }
    }

    var isItself: Bool { count == 1 && bytes[0] == 0x2e }
    var isParent: Bool { count == 2 && bytes[0] == 0x2e && bytes[1] == 0x2e }
}

/// What follows the next name of a path.
struct PathPart: BitwiseCopyable {
    /// No further name follows.
    var isLast = false
    /// The last one, with slashes behind it: it must be a directory.
    var hasSlash = false
}

/// What is left of a path: the buffer from `start` to its end.
struct PathCursor: BitwiseCopyable {
    var start: Int

    /// `ENAMETOOLONG` for 1024 bytes or more, and `EINVAL` for a zero, at which stock's copy
    /// would have ended. An empty one is the caller's to judge.
    init(_ path: RawSpan, into buffer: inout PathBuffer) throws(Errno) {
        if path.byteCount >= longestPath { throw .ENAMETOOLONG }
        start = longestPath - path.byteCount
        for index in 0..<path.byteCount {
            let byte = path.byte(index)
            if byte == 0 { throw .EINVAL }
            buffer[start + index] = byte
        }
    }

    var isEmpty: Bool { start == longestPath }

    func isAbsolute(_ buffer: borrowing PathBuffer) -> Bool {
        if isEmpty { return false }
        return buffer[start] == 0x2f
    }

    private func skippingSlashes(from index: Int, _ buffer: borrowing PathBuffer) -> Int {
        var at = index
        while at < longestPath {
            if buffer[at] != 0x2f { break }
            at += 1
        }
        return at
    }

    /// The next name goes into `name`. Nil when only slashes are left, as of `/`. `ENAMETOOLONG` for a name of more than 255
    /// bytes. What is left begins with the slashes behind the name, so that a link's text can
    /// go in front of them.
    mutating func next(_ buffer: borrowing PathBuffer, into name: inout NameBytes) throws(Errno) -> PathPart? {
        var at = skippingSlashes(from: start, buffer)
        if at == longestPath {
            start = at
            return nil
        }
        name.count = 0
        while at < longestPath {
            if buffer[at] == 0x2f { break }
            if name.count == Name.longest { throw .ENAMETOOLONG }
            name.bytes[name.count] = buffer[at]
            name.count += 1
            at += 1
        }
        start = at
        let isLast = skippingSlashes(from: at, buffer) == longestPath
        return PathPart(isLast: isLast, hasSlash: isLast && at != longestPath)
    }

    /// The text of a link in front of what is left. `ENOENT` for an empty one, and
    /// `ENAMETOOLONG` when both do not fit.
    mutating func prepend(_ link: RawSpan, into buffer: inout PathBuffer) throws(Errno) {
        let count = link.byteCount
        if count == 0 { throw .ENOENT }
        if count + (longestPath - start) >= longestPath { throw .ENAMETOOLONG }
        start -= count
        for index in 0..<count { buffer[start + index] = link.byte(index) }
    }
}
