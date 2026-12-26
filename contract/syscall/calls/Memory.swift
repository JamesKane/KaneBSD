// SPDX-License-Identifier: BSD-2-Clause
import ABI
import Arch
import Core
import KernelFoundation
import Maps
import Processes
import Security
import Vfs

// Memory (sys/vm/vm_mmap.c, vm_unix.c). The arguments' own checks are in the decoders.

private var lastPage: UInt64 { UInt64(UserRange.end) >> 12 }

/// The pages of `range` as the address space takes them: one that no program has is refused
/// by it.
private func span(_ range: Pages) -> PageSpan {
    PageSpan(first: range.start >> 12, count: min(range.count, lastPage + 1))
}

/// What of `mmap`'s words says which file and how.
private struct MapWords: BitwiseCopyable {
    var file: Int32
    var flags: UInt32
    var protection: UInt32
    var size: UInt64
    var offset: UInt64
}

/// A use of the memory object of the file of descriptor `number`, for a mapping, and what
/// its protection may be raised to. `EBADF`, `ENOTCAPABLE`, `EINVAL`, `ENODEV`, `EACCES`.
@inline(never) private func fileObject(
    _ call: MapWords, _ caller: borrowing Caller, _ context: inout Sleepable,
    _ object: inout Use<MemoryObject>?
) throws(Errno) -> Protection {
    let descriptor = Descriptor(call.file)
    let isShared = call.flags & Mmap.shared != 0
    var needed = CapabilityRights.CAP_MMAP
    if call.protection & 1 != 0 { needed = needed | .CAP_MMAP_R }
    if isShared && call.protection & 2 != 0 { needed = needed | .CAP_MMAP_W }
    if call.protection & 4 != 0 { needed = needed | .CAP_MMAP_X }
    let file = try caller.file.files.object.file(descriptor, needed, &context)
    var failure: Errno? = nil
    var allowed = Protection.none
    do throws(Errno) {
        let rights = try caller.file.files.object.rights(descriptor, &context)
        allowed = try keepVnode(file, call, rights, &context, &object)
    } catch {
        failure = error
    }
    file.end(&context)
    if let failure { throw failure }
    return allowed
}

/// Stock's `vn_mmap` and `vm_mmap_vnode`.
@inline(never) private func keepVnode(
    _ file: borrowing Use<File>, _ call: MapWords, _ rights: CapabilityRights,
    _ context: inout Sleepable, _ object: inout Use<MemoryObject>?
) throws(Errno) -> Protection {
    let isShared = call.flags & Mmap.shared != 0
    if !isShared && call.flags & Mmap.privately == 0 { throw .EINVAL }
    guard let vnode = file.vnodeUse() else { throw .ENODEV }
    let mode = file.object.mode
    var allowed = Protection.execute
    var failure: Errno? = nil
    if mode.contains(.read) { allowed = allowed.union(.read) } else if call.protection & 1 != 0 { failure = .EACCES }
    if !isShared || mode.contains(.write) {
        allowed = allowed.union(.write)
    } else if call.protection & 2 != 0 {
        failure = .EACCES
    }
    // What the descriptor's rights allow. A private mapping's writes are its own.
    var mapped = Protection.none
    if rights.contains(.CAP_MMAP_R) { mapped = mapped.union(.read) }
    if rights.contains(.CAP_MMAP_W) || !isShared { mapped = mapped.union(.write) }
    if rights.contains(.CAP_MMAP_X) { mapped = mapped.union(.execute) }
    allowed = allowed.intersection(mapped)
    let size = call.size
    if failure == nil && (call.offset > UInt64(Int64.max) || size > UInt64(Int64.max) - call.offset) {
        failure = .EINVAL
    }
    if failure == nil && vnode.object.kind != .file { failure = .EINVAL }
    if let failure {
        vnode.end(&context)
        throw failure
    }
    object = try vnode.memoryUse(&context)
    return allowed
}

extension Mmap: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let at = try or { () throws(Errno) in try make(caller, &context) }
        return .value(UInt(truncatingIfNeeded: at))
    }

    @inline(never) private borrowing func make(
        _ caller: borrowing Caller, _ context: inout Sleepable
    ) throws(Errno) -> UInt64 {
        let flags = self.flags
        var object: Use<MemoryObject>? = nil
        var maximum = Protection(rawValue: UInt8(truncatingIfNeeded: self.maximum))!
        if !(flags & Self.anonymous != 0) && !(flags & Self.guardPages != 0) {
            maximum = maximum.intersection(try fileObject(
                MapWords(file: file, flags: flags, protection: self.protection, size: size, offset: offset),
                caller, &context, &object))
        }
        let protection = Protection(rawValue: UInt8(truncatingIfNeeded: self.protection))!
        // Stock finds this as the entry is made.
        if !(flags & Self.guardPages != 0) && !maximum.contains(protection) { throw .EACCES }
        let pages = size >> 12
        let place: MapRequest<KernelWorld>.Place
        if (flags & Self.fixed != 0) {
            place = (flags & Self.exclusive != 0) ? .exclusive(address >> 12) : .fixed(address >> 12)
        } else {
            // A hint is rounded up, and one that is past every address is none.
            let hint = address > UInt64(UserRange.end) ? 0 : (address + 4095) >> 12
            place = .anywhere(hint: hint)
        }
        var request = MapRequest<KernelWorld>(place, pages: pages, protection)
        request.maximum = maximum
        request.isShared = (flags & Self.shared != 0)
        request.alignment = alignment
        if (flags & Self.guardPages != 0) {
            request.contents = .guardPages
        } else if (flags & Self.stack != 0) {
            // Stock's `security.bsd.stack_guard_page`.
            request.contents = .stack(guardPages: 1, isMain: false)
        }
        if let use = object.take() {
            request.object = consume use
            request.offset = offset >> 12
        }
        let start = try caller.space.object.map(request, &context)
        return start &+ inPage
    }
}

extension Munmap: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try or { () throws(Errno) in try caller.space.object.unmap(span(pages), &context) }
        return .value(0)
    }
}

extension Mprotect: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        if pages.count == 0 { return .value(0) }
        try or { () throws(Errno) in
            try caller.space.object.protect(
                span(pages), Protection(rawValue: UInt8(truncatingIfNeeded: protection))!,
                maximum: maximum.map { Protection(rawValue: UInt8(truncatingIfNeeded: $0))! }, &context)
        }
        return .value(0)
    }
}

extension Minherit: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        if pages.count == 0 { return .value(0) }
        let wanted: Inheritance = switch inheritance {
        case 0: .share
        case 1: .copy
        case 2: .none
        default: .zero
        }
        try or { () throws(Errno) in try caller.space.object.setInheritance(span(pages), wanted, &context) }
        return .value(0)
    }
}

extension Madvise: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try or { () throws(Errno) in
            // `MADV_PROTECT`: of the process, not of the range. Nothing kills for memory yet.
            if behaviour == 10 {
                try caller.file.credential.object.check(.PRIV_VM_MADV_PROTECT)
                return
            }
            if behaviour < 0 || behaviour > 9 { throw .EINVAL }
            guard let range = Pages(address, length), address &+ length <= UInt64(UserRange.end) else {
                throw .EINVAL
            }
            // `MADV_FREE`. The other advice changes nothing that a program can see.
            if behaviour == 5 && range.count != 0 { try caller.space.object.free(span(range), &context) }
        }
        return .value(0)
    }
}

/// `mincore`: a byte for each page, `MINCORE_INCORE` (1) for one that is in memory.
@inline(never) private func residency(
    _ range: Pages, to: UInt, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Errno) {
    let first = range.start >> 12
    if caller.space.object.residency(of: first, &context) == nil { throw .ENOMEM }
    var vector = to
    for page in first..<first + range.count {
        guard let isThere = caller.space.object.residency(of: page, &context) else { throw .ENOMEM }
        let one = InlineArray<1, UInt8>(repeating: isThere ? 1 : 0)
        try caller.space.object.copyOut(one.span.bytes, to: try UserRange(vector, count: 1), &context)
        vector &+= 1
    }
}

extension Mincore: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try or { () throws(Errno) in
            guard let range = Pages(address, length), range.start >> 12 + range.count <= lastPage else {
                throw .ENOMEM
            }
            try residency(range, to: vector, caller, &context)
        }
        return .value(0)
    }
}

extension Msync: SystemCall {
    /// A file of `tmpfs` is its pages: there is nothing to write back.
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try or { () throws(Errno) in
            let isMapped = pages.count == 0
                ? caller.space.object.residency(of: pages.start >> 12, &context) != nil
                : caller.space.object.isAllMapped(span(pages), &context)
            if !isMapped { throw .ENOMEM }
        }
        return .value(0)
    }
}

/// `RLIMIT_MEMLOCK` and the rest of stock's checks. No page can be kept in memory before
/// there is swap to keep it from: `ENOMEM` (docs/lld/address-spaces.md).
extension Mlock: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try or { () throws(Errno) in
            try caller.file.credential.object.check(.PRIV_VM_MLOCK)
            if Pages(address, length) == nil { throw .EINVAL }
            throw .ENOMEM
        }
        return .value(0)
    }
}

extension Munlock: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try or { () throws(Errno) in
            try caller.file.credential.object.check(.PRIV_VM_MUNLOCK)
            guard let range = Pages(address, length) else { throw .EINVAL }
            if range.count != 0 && !caller.space.object.isAllMapped(span(range), &context) { throw .ENOMEM }
        }
        return .value(0)
    }
}

extension Mlockall: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try or { () throws(Errno) in
            try caller.file.credential.object.check(.PRIV_VM_MLOCK)
            // `MCL_CURRENT` (1) and `MCL_FUTURE` (2).
            if how == 0 || how & ~3 != 0 { throw .EINVAL }
            throw .ENOMEM
        }
        return .value(0)
    }
}

extension Munlockall: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try or { () throws(Errno) in try caller.file.credential.object.check(.PRIV_VM_MUNLOCK) }
        return .value(0)
    }
}

/// `break`, of amd64 alone: the end of the data segment. An address below the segment only
/// asks where it ends.
extension Break: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        #if arch(x86_64)
        let limit = caller.file.limits.object[.data].current
        let end = try or { () throws(Errno) in
            try caller.space.object.moveBreak(to: address, dataLimit: limit, &context)
        }
        return .value(UInt(truncatingIfNeeded: end))
        #else
        throw .errno(.ENOSYS)
        #endif
    }
}
