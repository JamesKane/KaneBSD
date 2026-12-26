// SPDX-License-Identifier: BSD-2-Clause
import Synchronization
import Core
import KernelFoundation
import Vfs

// The devices that have no driver of their own: `null`, `zero`, `full`, `random` and
// `fd/N`, by stock's `dev/null/null.c` and `fs/devfs`.

/// The numbers by which the openers below know their device.
private enum Simple: UInt64, BitwiseCopyable, Sendable { case null = 1, zero, full, random }

/// **The gap: the kernel has no source of random numbers.** The loader's 64 bits are no
/// generator, and a weak one would be trusted by who reads `/dev/random`. So a read fails,
/// `ENXIO`, and the log says so once. Stock would make the reader wait until it is seeded,
/// which here would be for ever. What is written is taken and dropped.
private let hasSaidNoRandom = Atomic<Bool>(false)

/// An open file of one of them. The offset means nothing to it.
private struct DeviceFile: FileBody, ~Copyable {
    static var kind: FileKind { .vnode }
    let vnode: Use<Vnode>
    let device: Simple

    // As `VnodeFile`'s.
    deinit {}

    var isSeekable: Bool { true }
    borrowing func vnodeUse() -> Use<Vnode>? { vnode.share() }

    borrowing func read(_ data: inout DataMover, _ transfer: inout Transfer, _ context: inout Sleepable) throws(Failure) {
        switch device {
        // The end of the file, at once.
        case .null: transfer.isDone = true
        case .zero, .full:
            _ = data.takeZeros(data.remaining)
        case .random:
            if !hasSaidNoRandom.exchange(true, ordering: .relaxed) {
                log("devfs: /dev/random: the kernel has no source of random numbers yet")
            }
            throw .errno(.ENXIO)
        }
    }

    borrowing func write(_ data: inout DataMover, _ transfer: inout Transfer, _ context: inout Sleepable) throws(Failure) {
        if device == .full { throw .errno(.ENOSPC) }
        takeAll(&data)
    }

    borrowing func status(_ context: inout Sleepable) throws(Failure) -> FileStatus {
        try statusOfNode(vnode, &context)
    }

    /// Stock's truncation of a device does nothing, and succeeds.
    borrowing func truncate(to size: UInt64, _ transfer: Transfer, _ context: inout Sleepable) throws(Failure) {}

    consuming func close(_ context: inout Sleepable) {
        let last = vnode.share()
        _ = consume self
        last.end(&context)
    }
}

/// Takes the bytes of a write, and drops them.
@inline(never) private func takeAll(_ data: inout DataMover) {
    var dropped = InlineArray<64, UInt8>(repeating: 0)
    var elements = dropped.mutableSpan
    var bytes = elements.mutableBytes
    while data.remaining > 0 { if data.give(&bytes) == 0 { return } }
}

/// What `fstat` of a file on a device's node says, for a device's `FileBody`.
public func statusOfNode(_ vnode: borrowing Use<Vnode>, _ context: inout Sleepable) throws(Failure) -> FileStatus {
    var found: FileStatus? = nil
    var failure: Errno? = nil
    vnode.object.withShared(&context) { locked, context in
        do throws(Refusal) {
            found = try locked.status(&context)
        } catch {
            if case .errno(let errno) = error { failure = errno }
        }
    }
    guard let found else { throw .errno(failure ?? .EBADF) }
    return found
}

/// Makes the file of a device from its body and the use of its node, which the body has
/// shared. `ENOMEM`, and then both have ended.
public func openDeviceFile<B: FileBody & ~Copyable>(
    _ vnode: consuming Use<Vnode>, _ body: consuming B, _ mode: OpenMode, _ context: inout Sleepable
) throws(Failure) -> OpenResult {
    do throws(Errno) {
        let file = try File.open(body, mode)
        vnode.end(&context)
        return .file(file)
    } catch {
        vnode.end(&context)
        throw .errno(error)
    }
}

private func openSimple(
    _ number: UInt64, _ vnode: consuming Use<Vnode>, _ mode: OpenMode, _ caller: borrowing FileCaller,
    _ context: inout Sleepable
) throws(Failure) -> OpenResult {
    guard let device = Simple(rawValue: number) else { panic("devfs: an unknown device") }
    return try openDeviceFile(vnode, DeviceFile(vnode: vnode.share(), device: device), mode, &context)
}

/// `/dev/fd/N` is descriptor N of who opens it.
private func openDescriptor(
    _ number: UInt64, _ vnode: consuming Use<Vnode>, _ mode: OpenMode, _ caller: borrowing FileCaller,
    _ context: inout Sleepable
) throws(Failure) -> OpenResult {
    vnode.end(&context)
    return .descriptor(Descriptor(Int32(truncatingIfNeeded: number)))
}

private func simple(_ device: Simple) -> DevfsKind {
    .device(DeviceOpener(number: device.rawValue) { (number, vnode, mode, caller, context) throws(Failure) in
        try openSimple(number, vnode, mode, caller, &context)
    })
}

private func descriptor(_ number: UInt64) -> DevfsKind {
    .device(DeviceOpener(number: number) { (number, vnode, mode, caller, context) throws(Failure) in
        try openDescriptor(number, vnode, mode, caller, &context)
    })
}

/// The list, with what is always there. The terminals publish themselves (`Terminal`).
public func startDevfs(_ context: inout Sleepable) throws(Errno) {
    var entries = try Table<DevfsEntry>(capacity: mostEntries)
    // Stock's modes. The root is place 0, and in itself.
    try entries.append(DevfsEntry(directory: 0, name: "", kind: .directory, mode: 0o555, owner: 0, group: 0))
    try nodeList.start(SpinLock(NodeList(entries: entries), rank: .object))
    try publishDevice("null", simple(.null), mode: 0o666, &context)
    try publishDevice("zero", simple(.zero), mode: 0o666, &context)
    try publishDevice("full", simple(.full), mode: 0o666, &context)
    try publishDevice("random", simple(.random), mode: 0o644, &context)
    try publishDevice("urandom", .link("random"), mode: 0o755, &context)
    let fd = try publishDevice("fd", .directory, mode: 0o555, &context)
    try publishDevice("0", descriptor(0), mode: 0o666, in: fd, &context)
    try publishDevice("1", descriptor(1), mode: 0o666, in: fd, &context)
    try publishDevice("2", descriptor(2), mode: 0o666, in: fd, &context)
    try publishDevice("stdin", .link("fd/0"), mode: 0o755, &context)
    try publishDevice("stdout", .link("fd/1"), mode: 0o755, &context)
    try publishDevice("stderr", .link("fd/2"), mode: 0o755, &context)
}
