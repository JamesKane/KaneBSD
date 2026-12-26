// SPDX-License-Identifier: BSD-2-Clause
import ABI
import Core
import KernelFoundation
import Processes
import Security
import Vfs

// The calls that limit a descriptor (stock's `sys_capability.c`).

extension CapRightsLimit: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let descriptor = file, from = rights
        try or { () throws(Errno) in
            // Stock reads the first word for the version, and then as much as that says.
            let first = try caller.space.object.read(UInt64.self, from, &context)
            if first >> 62 != 0 { throw .EINVAL }
            let both = try caller.space.object.read((UInt64, UInt64).self, from, &context)
            guard let wanted = CapabilityRights(first: both.0, second: both.1) else { throw .EINVAL }
            try caller.file.files.object.limitRights(descriptor, wanted, &context)
        }
        return .value(0)
    }
}

extension CapRightsGet: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let descriptor = file, to = rights.rawValue
        try or { () throws(Errno) in
            let held = try caller.file.files.object.rights(descriptor, &context)
            var words = InlineArray<2, UInt64>(repeating: 0)
            words[0] = held.first
            words[1] = held.second
            try send(words.span.bytes, to: to, caller, &context)
        }
        return .value(0)
    }
}

private typealias Codes = InlineArray<256, UInt64>

/// Room for the codes of the two `ioctl` calls, which is too much for the stack.
private func makeCodes() throws(Errno) -> Table<Codes> {
    var table = try Table<Codes>(capacity: 1)
    try table.append(Codes(repeating: 0))
    return table
}

extension CapIoctlsLimit: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let descriptor = file, from = codes, count = count
        try or { () throws(Errno) in
            var table = try makeCodes()
            if count != 0 {
                var elements = table[0].mutableSpan
                var bytes = elements.mutableBytes
                var into = bytes._mutatingExtracting(0..<count * 8)
                try caller.space.object.copyIn(try UserRange(from.rawValue, count: count * 8), into: &into, &context)
            }
            try caller.file.files.object.limitIoctls(descriptor, table[0].span.extracting(0..<count), &context)
        }
        return .value(0)
    }
}

extension CapIoctlsGet: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let descriptor = file, to = codes.rawValue, most = most
        let count = try or { () throws(Errno) -> Int? in
            var table = try makeCodes()
            var all = table[0].mutableSpan
            var into = all._mutatingExtracting(0..<(to == 0 ? 0 : most))
            let count = try caller.file.files.object.ioctls(descriptor, &into, &context)
            if let count, to != 0 {
                try send(table[0].span.bytes.extracting(0..<min(count, most) * 8), to: to, caller, &context)
            }
            return count
        }
        // `CAP_IOCTLS_ALL`
        return .value(UInt(count ?? Int.max))
    }
}

extension CapFcntlsLimit: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let descriptor = file, commands = commands
        try or { () throws(Errno) in try caller.file.files.object.limitFcntls(descriptor, commands, &context) }
        return .value(0)
    }
}

extension CapFcntlsGet: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let descriptor = file, to = commands
        try or { () throws(Errno) in
            let held = try caller.file.files.object.fcntls(descriptor, &context)
            try copyOut(held.rawValue, to: to, of: caller, &context)
        }
        return .value(0)
    }
}
