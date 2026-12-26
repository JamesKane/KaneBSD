// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security

// `copy_file_range`: from one regular file to another, through a buffer of the kernel's, a
// part at a time. So what a part writes is whole, and the call as a whole is not.

/// Where one side of a copy begins.
public enum CopyPosition: BitwiseCopyable {
    /// The file's own offset, which moves.
    case file
    /// Here, and the offset stays.
    case at(Int64)
}

/// Stock's `vn_copy_file_range` for a filesystem without its own. Returns how many bytes, and
/// writes back where each side came to, for a position of the caller's. `EBADF`, `EINVAL`,
/// `EISDIR`, `EFBIG`.
public func copyRange(
    from source: borrowing Use<File>, _ sourcePosition: inout CopyPosition, to target: borrowing Use<File>,
    _ targetPosition: inout CopyPosition, count: Int, _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) -> Int {
    let inUse = source.vnodeUse(), outUse = target.vnodeUse()
    var first: Use<Vnode>? = inUse, second: Use<Vnode>? = outUse
    var result = 0
    var failure: Failure? = nil
    do throws(Failure) {
        switch first {
        case .some(let input):
            switch second {
            case .some(let output):
                let isSameOpen = source.objectAddress == target.objectAddress
                if isSameOpen, case .file = sourcePosition, case .file = targetPosition { throw .errno(.EINVAL) }
                if !target.object.mode.contains(.write) || target.object.mode.contains(.append)
                    || !source.object.mode.contains(.read) {
                    throw .errno(.EBADF)
                }
                if count == 0 { break }
                result = try copyAtPositions(source, &sourcePosition, input, target, &targetPosition, output,
                                             count: count, caller, &context)
            case .none: throw .errno(.EINVAL)
            }
        case .none: throw .errno(.EINVAL)
        }
    } catch {
        failure = error
    }
    first.take()?.end(&context)
    second.take()?.end(&context)
    if let failure { throw failure }
    return result
}

/// The offsets that are the files' are held for the whole copy, in the order of the files'
/// addresses.
private func copyAtPositions(
    _ source: borrowing Use<File>, _ sourcePosition: inout CopyPosition, _ input: borrowing Use<Vnode>,
    _ target: borrowing Use<File>, _ targetPosition: inout CopyPosition, _ output: borrowing Use<Vnode>,
    count: Int, _ caller: borrowing FileCaller, _ context: inout Sleepable
) throws(Failure) -> Int {
    let sizeLimit = caller.limits.object[.fileSize].current
    switch (sourcePosition, targetPosition) {
    case (.at(let from), .at(let to)):
        var from = UInt64(bitPattern: from), to = UInt64(bitPattern: to)
        if Int64(bitPattern: from) < 0 || Int64(bitPattern: to) < 0 { throw .errno(.EINVAL) }
        let moved = try copyParts(source, input, &from, target, output, &to, count: count, sizeLimit, &context)
        sourcePosition = .at(Int64(bitPattern: from))
        targetPosition = .at(Int64(bitPattern: to))
        return moved
    case (.file, .at(let to)):
        var to = UInt64(bitPattern: to)
        if Int64(bitPattern: to) < 0 { throw .errno(.EINVAL) }
        let moved = try withFileOffset(source, &context) { (from, context) throws(Failure) -> Int in
            try copyParts(source, input, &from, target, output, &to, count: count, sizeLimit, &context)
        }
        targetPosition = .at(Int64(bitPattern: to))
        return moved
    case (.at(let from), .file):
        var from = UInt64(bitPattern: from)
        if Int64(bitPattern: from) < 0 { throw .errno(.EINVAL) }
        let moved = try withFileOffset(target, &context) { (to, context) throws(Failure) -> Int in
            try copyParts(source, input, &from, target, output, &to, count: count, sizeLimit, &context)
        }
        sourcePosition = .at(Int64(bitPattern: from))
        return moved
    case (.file, .file):
        let number = UInt64(min(source.objectAddress, target.objectAddress))
        willTake(.offset, number)
        defer { hasReleased(number) }
        if source.objectAddress < target.objectAddress {
            return try source.object.position.withOffset(&context) { (from, context) throws(Failure) -> Int in
                try target.object.position.withOffset(&context) { (to, context) throws(Failure) -> Int in
                    try copyParts(source, input, &from, target, output, &to, count: count, sizeLimit, &context)
                }
            }
        }
        return try target.object.position.withOffset(&context) { (to, context) throws(Failure) -> Int in
            try source.object.position.withOffset(&context) { (from, context) throws(Failure) -> Int in
                try copyParts(source, input, &from, target, output, &to, count: count, sizeLimit, &context)
            }
        }
    }
}

private func copyParts(
    _ source: borrowing Use<File>, _ input: borrowing Use<Vnode>, _ from: inout UInt64,
    _ target: borrowing Use<File>, _ output: borrowing Use<Vnode>, _ to: inout UInt64, count: Int,
    _ sizeLimit: UInt64, _ context: inout Sleepable
) throws(Failure) -> Int {
    if input.object.kind == .directory || output.object.kind == .directory { throw .errno(.EISDIR) }
    if input.object.kind != .file || output.object.kind != .file { throw .errno(.EINVAL) }
    // No range may overlap itself.
    var left = min(count, Int(truncatingIfNeeded: Int64.max - Int64(max(from, to))))
    if input.objectAddress == output.objectAddress {
        let (low, high) = from <= to ? (from, to) : (to, from)
        if low + UInt64(left) > high { throw .errno(.EINVAL) }
    }
    var buffer = try makeScratch()
    var moved = 0
    do throws(Failure) {
        while left > 0 {
            let got = try copyIn(source, input, from, &buffer[0], most: left, &context)
            if got == 0 { break }
            let put = try copyOut(target, output, to, &buffer[0], count: got, sizeLimit, &context)
            from += UInt64(put)
            to += UInt64(put)
            moved += put
            left -= put
            if put < got { break }
            try lookAtSignals(&context)
        }
    } catch {
        // What was moved is told instead, as for a `write`.
        if moved == 0 { throw error }
    }
    return moved
}

@inline(never) private func copyIn(
    _ file: borrowing Use<File>, _ vnode: borrowing Use<Vnode>, _ at: UInt64, _ buffer: inout Scratch, most: Int,
    _ context: inout Sleepable
) throws(Failure) -> Int {
    let count = min(most, buffer.count)
    var elements = buffer.mutableSpan
    var all = elements.mutableBytes
    var part = all._mutatingExtracting(0..<count)
    var data = DataMover(&part)
    var transfer = Transfer(offset: at, mode: file.object.mode, sizeLimit: .max)
    transfer.request = count
    let place = lockFileRange(vnode, FileRange(at, at + UInt64(count)), isAlone: false, &context)
    defer { unlockFileRange(vnode, place, &context) }
    try file.read(&data, &transfer, &context)
    return data.moved
}

@inline(never) private func copyOut(
    _ file: borrowing Use<File>, _ vnode: borrowing Use<Vnode>, _ at: UInt64, _ buffer: inout Scratch, count: Int,
    _ sizeLimit: UInt64, _ context: inout Sleepable
) throws(Failure) -> Int {
    var elements = buffer.mutableSpan
    var all = elements.mutableBytes
    var part = all._mutatingExtracting(0..<count)
    var data = DataMover(&part)
    var transfer = Transfer(offset: at, mode: file.object.mode, sizeLimit: sizeLimit)
    transfer.request = count
    let place = lockFileRange(vnode, FileRange(at, at + UInt64(count)), isAlone: true, &context)
    defer { unlockFileRange(vnode, place, &context) }
    try file.write(&data, &transfer, &context)
    return data.moved
}
