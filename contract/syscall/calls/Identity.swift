// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Processes
import Security
import Signals
import Vfs

extension Getpid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        .value(UInt(truncatingIfNeeded: caller.process.object.id))
    }
}

extension Getppid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        .value(UInt(truncatingIfNeeded: caller.parentId(&context)))
    }
}

extension Getuid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        .value(UInt(caller.file.credential.object.realUser))
    }
}

extension Geteuid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        .value(UInt(caller.file.credential.object.user))
    }
}

extension Getgid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        .value(UInt(caller.file.credential.object.realGroup))
    }
}

extension Getegid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        .value(UInt(caller.file.credential.object.group))
    }
}

extension Issetugid: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        .value(caller.hasChangedIdentity(&context) ? 1 : 0)
    }
}

extension ThrSelf: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let number = Int(caller.thread)
        try or { () throws(Errno) in try copyOut(number, to: id, of: caller, &context) }
        return .value(0)
    }
}

extension Exit: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        .processEnds(.exited(status))
    }
}

extension ThrExit: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        if state.rawValue != 0 {
            // Stock does not look whether it could be stored, and wakes all who wait there.
            do throws(Errno) { try copyOut(1 as Int, to: state, of: caller, &context) } catch {}
            do throws(Errno) {
                var object: Use<MemoryObject>? = nil
                let key = try caller.umtxKey(UInt64(state.rawValue), isPrivate: false, &object, &context)
                wakeWord(key, count: Int32.max, &context)
            } catch {}
        }
        return .threadEnds
    }
}

extension SchedYield: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        withInterruptsMasked { masked in Exec(KernelWorld()).reschedule(.yield, &masked) }
        return .value(0)
    }
}

extension CapEnter: SystemCall {
    /// A gathering by another thread sends it back to begin again.
    static var restarts: Bool { true }

    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        if caller.file.credential.object.isInCapabilityMode { return .value(0) }
        _ = try programs.value.withCurrent { (thread) throws(Failure) in
            try caller.enterCapabilityMode(thread, &context)
        }
        return .value(0)
    }
}

extension CapGetmode: SystemCall {
    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let isIn: UInt32 = caller.file.credential.object.isInCapabilityMode ? 1 : 0
        try or { () throws(Errno) in try copyOut(isIn, to: mode, of: caller, &context) }
        return .value(0)
    }
}
