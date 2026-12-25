// SPDX-License-Identifier: BSD-2-Clause
import Arch
import Core
import KernelFoundation
import Vfs

// A file's bytes, in the pages of its memory object. A hole has no page, and reads as zeros.
// The object has the pages that the size needs, and the bytes of the last one after the
// file's end are zero, so that the file grows into zeros.

extension TmpFs {
    static func read(_ file: borrowing Locked<Self>, at: UInt64, _ data: inout DataMover,
                            _ context: inout Sleepable) throws(Refusal) {
        let node = file.node.file.share()
        if node.object.kind != .file { throw .errno(.EOPNOTSUPP) }
        if data.remaining == 0 { return }
        let size = node.object.attributes.size
        var offset = at
        while offset < size && data.remaining > 0 {
            let start = Int(offset % pageBytes)
            let count = Int(min(pageBytes - offset % pageBytes, size - offset, UInt64(data.remaining)))
            // For reading no page is made, so there is nothing to lack memory for.
            try refusing { () throws(Errno) in
                switch node.object.object {
                case .some(let object):
                    try object.withPage(offset / pageBytes, .read, &context) { bytes in
                        _ = data.take(bytes.bytes.extracting(start..<start + count))
                    }
                case .none: panic("tmpfs: a file without an object")
                }
            }
            offset += UInt64(count)
        }
        node.object.change { $0.accessed = currentTime() }
    }

    static func write(_ file: inout Locked<Self>, at: UInt64, _ data: inout DataMover,
                             _ context: inout Sleepable) throws(Refusal) {
        let node = file.node.file.share()
        if node.object.kind != .file { throw .errno(.EOPNOTSUPP) }
        let attributes = node.object.attributes
        if attributes.isImmutable { throw .errno(.EPERM) }
        // Stock's: `O_APPEND` may have been cleared since the file was opened.
        if attributes.isAppendOnly && at != attributes.size { throw .errno(.EPERM) }
        if data.remaining == 0 { return }
        let most = file.volume.maxFileSize
        if at >= most { throw .errno(.EFBIG) }
        // What is past the largest size is left, and asked for again.
        let end = at + min(UInt64(data.remaining), most - at)
        let size = attributes.size
        let grown = max(size, end)
        if pageCount(grown) > pageCount(size) { resizeObject(node.object, pageCount(grown), &context) }
        let moved = data.moved
        var offset = at
        var failure: Refusal? = nil
        while offset < end && failure == nil {
            failure = writePage(node.object, file.volume, &offset, end, &data, &context)
        }
        // Without memory, what is written stays, and the layer asks for the rest.
        if case .some(.lookAgain) = failure, data.moved != moved { failure = nil }
        // Stock's: a write that fails leaves the file as long as it was.
        setSize(node.object, file.volume, from: grown, to: failure == nil ? max(size, offset) : size, &context)
        if let failure { throw failure }
        node.object.change { $0.touchModified() }
    }

    /// The part of one page, from `offset` on, which moves on.
    @inline(never) private static func writePage(
        _ node: borrowing TmpNode, _ volume: borrowing Volume, _ offset: inout UInt64, _ end: UInt64,
        _ data: inout DataMover, _ context: inout Sleepable
    ) -> Refusal? {
        let page = offset / pageBytes
        let start = Int(offset % pageBytes)
        let count = Int(min(pageBytes - offset % pageBytes, end - offset))
        switch node.object {
        case .none: panic("tmpfs: a file without an object")
        case .some(let object):
            let isNew = object.object.withLock(&context) { state, _ in state.slot(page) == .empty }
            if isNew && !volume.takePage() { return .errno(.ENOSPC) }
            do throws(Errno) {
                try object.withPage(page, .write, &context) { bytes in
                    var part = bytes._mutatingExtracting(start..<start + count)
                    _ = data.give(&part)
                }
            } catch {
                if isNew { volume.givePages(1) }
                return .lookAgain(first: .memory)
            }
            if isNew { node.change { $0.pages += 1 } }
        }
        offset += UInt64(count)
        return nil
    }

    private static func resizeObject(_ node: borrowing TmpNode, _ pages: UInt64, _ context: inout Sleepable) {
        switch node.object {
        case .some(let object): object.resize(to: pages, &context)
        case .none: panic("tmpfs: a file without an object")
        }
    }

    /// The file has `new` bytes from now on, and its object the pages for `old`. Pages that
    /// go are taken out of all page tables, and the rest of the last one is zeroed. It needs
    /// no memory, so it cannot fail.
    static func setSize(
        _ node: borrowing TmpNode, _ volume: borrowing Volume, from old: UInt64, to new: UInt64,
        _ context: inout Sleepable
    ) {
        if new < old {
            zeroTail(node, new, &context)
            var gone: UInt64 = 0
            switch node.object {
            case .none: panic("tmpfs: a file without an object")
            case .some(let object):
                var cursor = pageCount(new)
                while let page = object.object.withLock(&context, { state, _ in
                    state.nextPage(from: cursor, before: .max)
                }) {
                    gone += 1
                    cursor = page + 1
                }
            }
            node.change { $0.pages -= gone }
            volume.givePages(gone)
        }
        if pageCount(new) != pageCount(old) { resizeObject(node, pageCount(new), &context) }
        node.change { $0.size = new }
    }

    /// Zeros after `size` in its page, if that is there.
    private static func zeroTail(_ node: borrowing TmpNode, _ size: UInt64, _ context: inout Sleepable) {
        let start = Int(size % pageBytes)
        if start == 0 { return }
        let page = size / pageBytes
        switch node.object {
        case .none: panic("tmpfs: a file without an object")
        case .some(let object):
            if object.object.withLock(&context, { state, _ in state.slot(page) == .empty }) { return }
            do throws(Errno) {
                try object.withPage(page, .write, &context) { bytes in
                    for index in start..<bytes.byteCount { bytes.storeBytes(of: 0, toByteOffset: index, as: UInt8.self) }
                }
            } catch {
                panic("tmpfs: no page that was there")
            }
        }
    }

    static func truncate(_ file: inout Locked<Self>, to size: UInt64, _ context: inout Sleepable) throws(Refusal) {
        let node = file.node.file.share()
        switch node.object.kind {
        case .file: break
        case .directory: throw .errno(.EISDIR)
        // Stock's: nothing to cut.
        case .characterDevice, .fifo: return
        default: throw .errno(.EOPNOTSUPP)
        }
        let attributes = node.object.attributes
        if attributes.isImmutable || attributes.isAppendOnly { throw .errno(.EPERM) }
        if size > file.volume.maxFileSize { throw .errno(.EFBIG) }
        setSize(node.object, file.volume, from: attributes.size, to: size, &context)
        node.object.change { $0.touchModified() }
    }
}
