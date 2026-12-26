// SPDX-License-Identifier: BSD-2-Clause
import ABI
import Core
import KernelFoundation
import Processes
import Security
import Vfs

// Limits, priorities and usage (sys/kern/kern_resource.c).

extension Getrlimit: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let now = caller.file.limits.object[Limits.Kind(rawValue: Int(which))!]
        try or { () throws(Errno) in
            var words = InlineArray<2, UInt64>(repeating: now.current)
            words[1] = now.maximum
            try copyOut(words, to: limit.rawValue, of: caller, &context)
        }
        return .value(0)
    }
}

extension Setrlimit: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try or { () throws(Errno) in
            var words = InlineArray<2, UInt64>(repeating: 0)
            try copyIn(&words, count: 16, from: limit.rawValue, of: caller, &context)
            if which >= 17 { throw .EINVAL }
            try caller.setLimit(
                Limits.Kind(rawValue: Int(which))!, to: Limits.Limit(current: words[0], maximum: words[1]), &context)
        }
        return .value(0)
    }
}

extension Getrlimitusage: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try or { () throws(Errno) in
            guard which < 17, let kind = Limits.Kind(rawValue: Int(which)) else { throw .EINVAL }
            var used: UInt64 = 0
            switch kind {
            // Stock keeps no use of these.
            case .fileSize, .core: throw .ENXIO
            case .processes:
                used = caller.processCount(of: isEffective ? caller.file.credential.object.user : caller.file.credential.object.realUser, &context)
            case .openFiles: used = UInt64(caller.file.files.object.openCount(&context))
            case .addressSpace: used = caller.space.object.mappedBytes(&context)
            // What is not counted yet.
            default: break
            }
            try copyOut(InlineArray<1, UInt64>(repeating: used), to: result.rawValue, of: caller, &context)
        }
        return .value(0)
    }
}

/// Stock's capability mode lets a process ask and set only its own.
private func checkOwn(_ which: Int32, _ who: Int32, _ caller: borrowing Caller) throws(Errno) {
    if !caller.file.credential.object.isInCapabilityMode { return }
    // `PRIO_PROCESS`.
    if which != 0 || (who != 0 && who != caller.process.object.id) { throw .ECAPMODE }
}

extension Getpriority: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let value = try or { () throws(Errno) in
            try checkOwn(which, who, caller)
            return try caller.priority(which, who, &context)
        }
        return .value(UInt(bitPattern: Int(value)))
    }
}

extension Setpriority: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        try or { () throws(Errno) in
            try checkOwn(which, who, caller)
            try caller.setPriority(which, who, priority, &context)
        }
        return .value(0)
    }
}

extension Getrusage: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        // No CPU time or other use is counted yet: the caller's own and its thread's are
        // zero.
        var use = ResourceUsage()
        if who == -1 { use = caller.childrensUsage(&context) }
        try or { () throws(Errno) in try writeUsage(use, to: usage.rawValue, of: caller, &context) }
        return .value(0)
    }
}
