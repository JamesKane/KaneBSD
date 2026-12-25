// SPDX-License-Identifier: BSD-2-Clause
import Foundation

/// The machines that this `kb` runs, so that they end with it. A signal to the process group
/// is not enough: a program started from a thread of Dispatch's blocks SIGTERM, and `timeout`
/// once left a machine behind that ran for hours.
enum RunningMachines {
    private static let most = 64
    /// Process ids of our own children, 0 where none is. Changed under the lock. The handler,
    /// which may not take one, only reads.
    nonisolated(unsafe) private static let places = {
        let places = UnsafeMutablePointer<pid_t>.allocate(capacity: most)
        places.initialize(repeating: 0, count: most)
        return places
    }()
    private static let lock = NSLock()

    /// Before the first machine.
    static func endWithUs() {
        // Made here, and not in the handler.
        _ = places
        for number in [SIGHUP, SIGINT, SIGTERM] {
            signal(number) { number in
                RunningMachines.endAll()
                // As if there were no handler, so that whoever waits for us sees why.
                signal(number, SIG_DFL)
                raise(number)
            }
        }
        atexit { RunningMachines.endAll() }
    }

    private static func endAll() {
        for index in 0..<most where places[index] != 0 { kill(places[index], SIGKILL) }
    }

    static func add(_ process: pid_t) { replace(0, by: process) }
    static func remove(_ process: pid_t) { replace(process, by: 0) }

    private static func replace(_ old: pid_t, by new: pid_t) {
        lock.lock()
        defer { lock.unlock() }
        guard let index = (0..<most).first(where: { places[$0] == old }) else { fatalError("too many machines at once") }
        places[index] = new
    }
}
