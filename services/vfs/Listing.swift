// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation

// `getdirentries` (docs/lld/vnode-layer.md, Open files). The offset of an open directory is
// the filesystem's cookie of the next entry. The offset is held for the whole call, and the
// directory's lock only while a part is read, never while it goes to the program.

/// The room for one part: 1024 bytes hold any one entry.
typealias Scratch = InlineArray<1024, UInt8>

/// 1024 bytes that are not on the stack. `ENOMEM`.
func makeScratch() throws(Failure) -> Table<Scratch> {
    do throws(Errno) {
        var buffer = try Table<Scratch>(capacity: 1)
        try buffer.append(Scratch(repeating: 0))
        return buffer
    } catch {
        throw .errno(error)
    }
}

extension Use where Object == File {
    /// As many entries from the offset on as stock's records of them take no more than
    /// `limit`. Each part is lent to `emit` as `DirectoryEntries` wrote it; the offset moves
    /// past a part once it is taken. Returns the offset that the call began at. `EBADF`,
    /// `EINVAL` for what is on no vnode, `ENOENT` for a removed directory, `ENOTDIR`.
    public borrowing func readDirectory(
        limit: Int, _ context: inout Sleepable, _ emit: (RawSpan, inout Sleepable) throws(Failure) -> Void
    ) throws(Failure) -> Int64 {
        guard let found = vnodeUse() else { throw .errno(.EINVAL) }
        var vnode: Use<Vnode>? = found
        var result: Int64 = 0
        var failure: Failure? = nil
        do throws(Failure) {
            if !object.mode.contains(.read) { throw .errno(.EBADF) }
            switch vnode {
            case .some(let vnode):
                // Stock looks for the removed before the kind: a removed file has no links.
                if try statusOf(vnode, &context).links == 0 { throw .errno(.ENOENT) }
                if vnode.object.kind != .directory { throw .errno(.ENOTDIR) }
                result = try list(vnode, limit: limit, &context, emit)
            case .none: break
            }
        } catch {
            failure = error
        }
        vnode.take()?.end(&context)
        if let failure { throw failure }
        return result
    }

    private borrowing func list(
        _ vnode: borrowing Use<Vnode>, limit: Int, _ context: inout Sleepable,
        _ emit: (RawSpan, inout Sleepable) throws(Failure) -> Void
    ) throws(Failure) -> Int64 {
        var buffer = try makeScratch()
        return try withFileOffset(self, &context) { (offset, context) throws(Failure) -> Int64 in
            let start = Int64(bitPattern: offset)
            var left = limit
            while true {
                let part = try readPart(vnode, from: offset, &buffer[0], stockLimit: left, &context)
                if part.used == 0 {
                    // Stock's answer when not even one entry fits.
                    if !part.isAtEnd && left == limit { throw .errno(.EINVAL) }
                    break
                }
                try emit(buffer[0].span.bytes.extracting(0..<part.used), &context)
                offset = part.next
                left -= part.stockBytes
                if part.isAtEnd { break }
                try lookAtSignals(&context)
            }
            return start
        }
    }
}

private struct Part: BitwiseCopyable {
    var used = 0
    var stockBytes = 0
    var next: UInt64 = 0
    var isAtEnd = false
}

/// One hold of the directory's lock. A second try starts the part over.
@inline(never) private func readPart(
    _ vnode: borrowing Use<Vnode>, from cookie: UInt64, _ buffer: inout Scratch, stockLimit: Int,
    _ context: inout Sleepable
) throws(Failure) -> Part {
    var part = Part()
    try retrying(&context) { (context) throws(Refusal) in
        try vnode.object.withShared(&context) { (locked, context) throws(Refusal) in
            var elements = buffer.mutableSpan
            var entries = DirectoryEntries(elements.mutableBytes, stockLimit: stockLimit)
            part.isAtEnd = try locked.readDirectory(from: cookie, &entries, &context)
            part.used = entries.used
            part.stockBytes = entries.stockBytes
        }
    }
    var last = cookie
    buffer.span.bytes.extracting(0..<part.used).forEachEntry { _, _, _, next in last = next }
    part.next = last
    return part
}

extension RawSpan {
    fileprivate func forEachEntry(_ body: (RawSpan, UInt64, VnodeKind, UInt64) -> Void) {
        DirectoryEntries.forEach(in: self, body)
    }
}
