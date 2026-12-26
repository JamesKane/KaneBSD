// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Processes
import Security
import Signals
import Vfs

extension Umask: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        .value(UInt(caller.file.directories.object.setCreationMask(mask, &context)))
    }
}

extension Close: SystemCall {
    // `restarts` is false: the descriptor is gone already, and a restart could close another.
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try or { () throws(Errno) in try caller.file.files.object.close(file, &context) }
        return .value(0)
    }
}

extension Dup: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let limit = caller.file.mostDescriptors
        // The table takes a limit of 0 for a bad `F_DUPFD`: stock's `dup` says `EBADF`.
        if limit == 0 { throw .errno(.EBADF) }
        let new = try or { () throws(Errno) in
            try caller.file.files.object.duplicate(file, limit: limit, &context)
        }
        return .value(UInt(truncatingIfNeeded: new.rawValue))
    }
}

extension Dup2: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let limit = caller.file.mostDescriptors
        let new = try or { () throws(Errno) in
            try caller.file.files.object.duplicate(from, onto: to, limit: limit, &context)
        }
        return .value(UInt(truncatingIfNeeded: new.rawValue))
    }
}

/// The file of a descriptor for `read` or `write`, which the caller ends.
func lookUp(
    _ file: Descriptor, _ needed: CapabilityRights, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Failure) -> Use<File> {
    try or { () throws(Errno) in try caller.file.files.object.file(file, needed, &context) }
}

/// `read` and `readv`, once the buffers are known. `file` is ended here.
@inline(never) func read(
    _ file: consuming Use<File>, into buffers: borrowing Buffers, at position: Int64? = nil, _ caller: borrowing Caller,
    _ context: inout Sleepable
) throws(Failure) -> Reply {
    var moved = 0
    var failure: Failure? = nil
    do throws(Failure) {
        moved = try file.read(into: buffers, of: caller.space.object, at: position, &context)
    } catch {
        failure = error
    }
    file.end(&context)
    if let failure { throw failure }
    return .value(UInt(moved))
}

/// `write` and `writev`.
@inline(never) func write(
    _ file: consuming Use<File>, from buffers: borrowing Buffers, at position: Int64? = nil, _ caller: borrowing Caller,
    _ context: inout Sleepable
) throws(Failure) -> Reply {
    var moved = 0
    var failure: WriteFailure? = nil
    do throws(WriteFailure) {
        moved = try file.write(from: buffers, of: caller.space.object, at: position, caller.file, &context)
    } catch {
        failure = error
    }
    file.end(&context)
    switch failure {
    case nil: return .value(UInt(moved))
    case .failure(let failure): throw failure
    case .brokenPipe:
        // With nothing held.
        caller.raise(.pipe, &context)
        throw .errno(.EPIPE)
    }
}

/// One range of a program as the file layer takes it.
func buffers(_ start: UInt, _ count: Int) throws(Failure) -> Buffers {
    try or { () throws(Errno) in try Buffers(programRange(start, count)) }
}

extension Read: SystemCall {
    static var restarts: Bool { true }

    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let buffers = try buffers(buffer.rawValue, count)
        return try read(lookUp(file, .CAP_READ, caller, &context), into: buffers, caller, &context)
    }
}

extension Write: SystemCall {
    static var restarts: Bool { true }

    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let buffers = try buffers(buffer.rawValue, count)
        return try write(lookUp(file, .CAP_WRITE, caller, &context), from: buffers, caller, &context)
    }
}

/// Stock's `copyinuio`: the whole array is read, and its lengths are looked at after. So an
/// entry that cannot be read is `EFAULT`, also after one that is too long.
@inline(never) func buffers(
    _ list: VectorList, _ caller: borrowing Caller, _ context: inout Sleepable
) throws(Failure) -> Buffers {
    try or { () throws(Errno) in
        let entry = MemoryLayout<(UInt, UInt)>.stride
        // Stock's one copy of all of it. amd64's `copyin` looks at the address also when it
        // has nothing to copy, and the other two do not.
        #if arch(x86_64)
        _ = try UserRange(list.start.rawValue, count: list.count * entry)
        #else
        if list.count > 0 { _ = try UserRange(list.start.rawValue, count: list.count * entry) }
        #endif
        var buffers = try Buffers(capacity: list.count)
        var total: UInt = 0
        var isTooLong = false
        for index in 0..<list.count {
            let at = UserInput(truncatingIfNeeded: list.start.rawValue + UInt(index * entry))
            let (base, length) = try caller.space.object.read((UInt, UInt).self, at, &context)
            if length > UInt(Buffers.most) - total { isTooLong = true }
            if isTooLong { continue }
            total += length
            try buffers.append(programRange(base, Int(length)))
        }
        if isTooLong { throw .EINVAL }
        return buffers
    }
}

extension Readv: SystemCall {
    static var restarts: Bool { true }

    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let buffers = try buffers(vectors, caller, &context)
        return try read(lookUp(file, .CAP_READ, caller, &context), into: buffers, caller, &context)
    }
}

extension Writev: SystemCall {
    static var restarts: Bool { true }

    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let buffers = try buffers(vectors, caller, &context)
        return try write(lookUp(file, .CAP_WRITE, caller, &context), from: buffers, caller, &context)
    }
}
