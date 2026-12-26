// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security

// `read`, `write`, their positioned and vectored forms, and `lseek` (docs/lld/vnode-layer.md,
// Open files). In this order: the offset's flag; the range in the file; then, part by part,
// hold the program's pages, and only then whatever the file takes to move the data: the write
// section and the vnode's lock (`VnodeFile`), or a pipe's lock.
//
// The caller has looked up the file with the rights that the call asks (`DescriptorTable`).

/// How a `write` fails. A pipe without a reader is told apart: the call posts `SIGPIPE` for
/// it, once nothing is held.
public enum WriteFailure: Error, Equatable {
    case failure(Failure)
    /// `EPIPE`, and `SIGPIPE`.
    case brokenPipe
}

/// Stock's `SEEK_` numbers.
public enum Whence: Int32, BitwiseCopyable, Sendable { case set = 0, current, end, data, hole }

/// The most that is held, and moved under one hold of a lock.
private var mostAtOnce: Int { 16 * 4096 }

/// What has been moved, also when the call fails.
private struct Progress: BitwiseCopyable {
    var index = 0
    var within = 0
    var moved = 0

    /// The next part of the buffers: as much as can be held at once.
    mutating func part(_ buffers: borrowing Buffers) -> UserRange {
        while within == buffers[index].count { (index, within) = (index + 1, 0) }
        let range = buffers[index]
        let start = range.start + UInt(within)
        let count = min(range.count - within, mostAtOnce - Int(start & 4095))
        do throws(Errno) {
            return try UserRange(start, count: count)
        } catch {
            panic("a part of a program's range is none")
        }
    }

    mutating func advance(_ count: Int) {
        within += count
        moved += count
    }
}

/// Whether a call that has moved something says how much instead of failing, as stock's
/// `dofileread`, `dofilewrite` and `pipe_write` do.
private func isForgiven(_ failure: Failure) -> Bool {
    switch failure {
    case .interrupted, .overFileLimit: true
    case .errno(let errno): errno == .EWOULDBLOCK || errno == .EPIPE
    }
}

/// One part. False: there is nothing more to do.
@inline(never) private func movePart(
    _ file: borrowing Use<File>, isWrite: Bool, _ buffers: borrowing Buffers, _ memory: borrowing AddressSpace,
    _ transfer: inout Transfer, _ progress: inout Progress, _ context: inout Sleepable
) throws(Failure) -> Bool {
    let range = progress.part(buffers)
    let held = memory.hold(range, isWritten: !isWrite, &context)
    var data = held.mover()
    transfer.isCut = held.count < range.count
    transfer.moved = progress.moved
    defer {
        transfer.offset &+= UInt64(data.moved)
        progress.advance(data.moved)
    }
    if isWrite { try file.write(&data, &transfer, &context) } else { try file.read(&data, &transfer, &context) }
    return data.remaining == 0 && !transfer.isCut && !transfer.isDone && transfer.moved + data.moved < buffers.total
}

private func moveParts(
    _ file: borrowing Use<File>, isWrite: Bool, _ buffers: borrowing Buffers, _ memory: borrowing AddressSpace,
    _ transfer: inout Transfer, _ context: inout Sleepable
) throws(Failure) -> Int {
    var progress = Progress()
    do throws(Failure) {
        while try movePart(file, isWrite: isWrite, buffers, memory, &transfer, &progress, &context) {}
    } catch {
        if progress.moved == 0 || !isForgiven(error) { throw error }
    }
    return progress.moved
}

/// The range in the file, and the parts inside it.
@inline(never) private func moveInRange(
    _ file: borrowing Use<File>, isWrite: Bool, _ buffers: borrowing Buffers, _ memory: borrowing AddressSpace,
    _ transfer: inout Transfer, _ context: inout Sleepable
) throws(Failure) -> Int {
    guard let vnode = file.vnodeUse() else {
        return try moveParts(file, isWrite: isWrite, buffers, memory, &transfer, &context)
    }
    var place: Int? = nil
    // Only a regular file's bytes have ranges.
    if vnode.object.kind == .file {
        let (end, overflow) = transfer.offset.addingReportingOverflow(UInt64(buffers.total))
        let isAppend = isWrite && transfer.mode.contains(.append)
        let range = isAppend ? FileRange.whole : FileRange(transfer.offset, overflow ? .max : end)
        place = lockFileRange(vnode, range, isAlone: isWrite, &context)
    }
    var moved = 0
    var failure: Failure? = nil
    do throws(Failure) {
        moved = try moveParts(file, isWrite: isWrite, buffers, memory, &transfer, &context)
    } catch {
        failure = error
    }
    if let place { unlockFileRange(vnode, place, &context) }
    vnode.end(&context)
    if let failure { throw failure }
    return moved
}

/// Lends the file's offset (`PositionGate`), and notes it among the thread's locks.
private func withFileOffset<R: ~Copyable, E: Error>(
    _ file: borrowing Use<File>, _ context: inout Sleepable,
    _ body: (inout UInt64, inout Sleepable) throws(E) -> R
) throws(E) -> R {
    let number = UInt64(file.objectAddress)
    willTake(.offset, number)
    defer { hasReleased(number) }
    return try file.object.position.withOffset(&context, body)
}

/// A call without a position of its own begins at the file's offset and moves it, if the file
/// has one that matters: a pipe or a terminal has none, so its reader holds nothing while it
/// waits.
private func move(
    _ file: borrowing Use<File>, isWrite: Bool, _ buffers: borrowing Buffers, _ memory: borrowing AddressSpace,
    at position: Int64?, sizeLimit: UInt64, _ context: inout Sleepable
) throws(Failure) -> Int {
    var transfer = Transfer(offset: 0, mode: file.object.mode, sizeLimit: sizeLimit)
    transfer.request = buffers.total
    if let position {
        transfer.offset = UInt64(position)
        return try moveInRange(file, isWrite: isWrite, buffers, memory, &transfer, &context)
    }
    if !file.object.hasOffset {
        return try moveInRange(file, isWrite: isWrite, buffers, memory, &transfer, &context)
    }
    return try withFileOffset(file, &context) { (offset, context) throws(Failure) -> Int in
        transfer.offset = offset
        // It moves also when the call fails part of the way, as on stock.
        defer { offset = transfer.offset }
        return try moveInRange(file, isWrite: isWrite, buffers, memory, &transfer, &context)
    }
}

/// Stock's checks of a positioned call, after the mode.
private func checkPosition(_ file: borrowing Use<File>, _ position: Int64?) throws(Failure) {
    guard let position else { return }
    if !file.object.isSeekable { throw .errno(.ESPIPE) }
    if position < 0 { throw .errno(.EINVAL) }
}

/// A `write` of nothing to a pipe still says whether there is a reader.
@inline(never) private func writeNothing(
    _ file: borrowing Use<File>, _ context: inout Sleepable
) throws(Failure) {
    var byte = InlineArray<1, UInt8>(repeating: 0)
    var elements = byte.mutableSpan
    var bytes = elements.mutableBytes
    var none = bytes._mutatingExtracting(0..<0)
    var data = DataMover(&none)
    var transfer = Transfer(offset: 0, mode: file.object.mode, sizeLimit: .max)
    try file.write(&data, &transfer, &context)
}

/// A `writev` to a pipe of at most `PIPE_BUF` is whole as a `write` is, so its pieces are put
/// together first. A bad one puts nothing in.
@inline(never) private func writeGathered(
    _ file: borrowing Use<File>, _ buffers: borrowing Buffers, _ memory: borrowing AddressSpace,
    _ context: inout Sleepable
) throws(Failure) -> Int {
    var gathered = InlineArray<512, UInt8>(repeating: 0)
    var elements = gathered.mutableSpan
    var bytes = elements.mutableBytes
    var progress = Progress()
    while progress.moved < buffers.total {
        let range = progress.part(buffers)
        let held = memory.hold(range, isWritten: false, &context)
        if held.count < range.count { throw .errno(.EFAULT) }
        var from = held.mover()
        var into = bytes._mutatingExtracting(progress.moved..<progress.moved + range.count)
        progress.advance(from.give(&into))
    }
    var whole = bytes._mutatingExtracting(0..<progress.moved)
    var data = DataMover(&whole)
    var transfer = Transfer(offset: 0, mode: file.object.mode, sizeLimit: .max)
    transfer.request = progress.moved
    try file.write(&data, &transfer, &context)
    return data.moved
}

extension Use where Object == File {
    /// `read`, `readv`, and with a position `pread` and `preadv`. Returns how many bytes, 0 at
    /// the end of the file.
    public borrowing func read(
        into buffers: borrowing Buffers, of memory: borrowing AddressSpace, at position: Int64? = nil,
        _ context: inout Sleepable
    ) throws(Failure) -> Int {
        if !object.mode.contains(.read) { throw .errno(.EBADF) }
        try checkPosition(self, position)
        if buffers.total == 0 { return 0 }
        return try move(self, isWrite: false, buffers, memory, at: position, sizeLimit: .max, &context)
    }

    /// `write`, `writev`, and with a position `pwrite` and `pwritev`. Returns how many bytes.
    public borrowing func write(
        from buffers: borrowing Buffers, of memory: borrowing AddressSpace, at position: Int64? = nil,
        _ caller: borrowing FileCaller, _ context: inout Sleepable
    ) throws(WriteFailure) -> Int {
        do throws(Failure) {
            if !object.mode.contains(.write) { throw .errno(.EBADF) }
            try checkPosition(self, position)
            if object.kind == .pipe {
                if buffers.total == 0 {
                    try writeNothing(self, &context)
                    return 0
                }
                if buffers.count > 1 && buffers.total <= pipeAtomicBytes {
                    return try writeGathered(self, buffers, memory, &context)
                }
            }
            if buffers.total == 0 { return 0 }
            return try move(self, isWrite: true, buffers, memory, at: position,
                            sizeLimit: caller.limits.object[.fileSize].current, &context)
        } catch {
            if case .errno(let errno) = error, errno == .EPIPE { throw .brokenPipe }
            throw .failure(error)
        }
    }

    /// `ftruncate`: `EINVAL` if it is not open for writing, and for what has no size.
    public borrowing func setSize(
        _ size: Int64, _ caller: borrowing FileCaller, _ context: inout Sleepable
    ) throws(Failure) {
        if size < 0 { throw .errno(.EINVAL) }
        let transfer = Transfer(offset: 0, mode: object.mode, sizeLimit: caller.limits.object[.fileSize].current)
        try truncate(to: UInt64(size), transfer, &context)
    }

    /// `lseek`, which returns the new offset. `ESPIPE` for a file without one.
    public borrowing func seek(
        _ distance: Int64, _ whence: Whence, _ context: inout Sleepable
    ) throws(Failure) -> Int64 {
        if !object.isSeekable { throw .errno(.ESPIPE) }
        return try withFileOffset(self, &context) { (offset, context) throws(Failure) -> Int64 in
            var from: Int64 = 0
            var new: Int64
            switch whence {
            case .set: new = distance
            case .current, .end:
                from = Int64(bitPattern: offset)
                if whence == .end { from = Int64(bitPattern: try status(&context).size) }
                let (sum, overflow) = from.addingReportingOverflow(distance)
                if overflow { throw .errno(.EOVERFLOW) }
                new = sum
            case .data, .hole:
                // A file without holes: all of it is data, and after it is the one hole.
                let size = Int64(bitPattern: try status(&context).size)
                if distance < 0 || distance >= size { throw .errno(.ENXIO) }
                new = whence == .data ? distance : size
            }
            if new < 0 { throw .errno(.EINVAL) }
            offset = UInt64(new)
            return new
        }
    }
}
