// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Processes

/// `execve` and `fexecve`: the registers are the new program's already, or the process ends
/// as this thread goes back.
private func answer(_ outcome: Executed) -> Reply {
    switch outcome {
    case .started, .killed: .registersAreSet
    }
}

extension Execve: SystemCall {
    /// A gathering by another thread sends it back to begin again.
    static var restarts: Bool { true }

    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let outcome = try programs.value.withCurrent { (thread) throws(Failure) in
            try thread.execute(path, or: -1, arguments, environment, &caller, &context)
        }
        guard let outcome else { panic("execve by a thread that has no program") }
        return answer(outcome)
    }
}

extension Fexecve: SystemCall {
    static var restarts: Bool { true }

    consuming func perform(_ caller: inout Caller, _ context: inout Sleepable) throws(Failure) -> Reply {
        let outcome = try programs.value.withCurrent { (thread) throws(Failure) in
            try thread.execute(nil, or: file, arguments, environment, &caller, &context)
        }
        guard let outcome else { panic("fexecve by a thread that has no program") }
        return answer(outcome)
    }
}
