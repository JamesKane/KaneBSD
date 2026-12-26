// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security
import Synchronization
import Vfs

/// What a program's thread has of its process, for itself: so a system call takes no lock and
/// counts nothing for it (docs/lld/syscall-path.md, A call is a type). It belongs to the
/// thread, which lends it to each call by `ProgramThread.withCaller`.
///
/// It is brought up to date at the start of a call and not in the middle, so a call sees one
/// credential from its start to its end.
public struct Caller: ~Copyable {
    /// `td_tid`.
    public let thread: Int32
    public let process: Ref<Process>
    public private(set) var contract = Contract.freebsd
    /// The process's when this was last taken. Its first is 1.
    private var generation: UInt64 = 0
    private var ownSpace: Use<AddressSpace>? = nil
    private var ownFile: FileCaller? = nil

    init(thread: Int32, process: consuming Ref<Process>) {
        self.thread = thread
        self.process = process
    }

    /// Its memory. A process that has none does not call.
    public var space: Use<AddressSpace> {
        _read { yield ownSpace! }
    }

    /// Descriptors, directories, credential and limits, as the file layer takes them.
    public var file: FileCaller {
        _read { yield ownFile! }
    }

    /// Takes anew what the process has, if any of it has been put in another's place.
    public mutating func refresh(_ context: inout Sleepable) {
        // Acquiring: pairs with `lentHasChanged`. One that comes a moment later is seen by the
        // next call, as on stock.
        if process.object.lentGeneration.load(ordering: .acquiring) != generation { takeAnew(&context) }
    }

    @inline(never) private mutating func takeAnew(_ context: inout Sleepable) {
        empty(&context)
        let process = process.share()
        process.object.state.withLock(&context) { state, _ in
            // Relaxed: it changes only under this lock.
            generation = process.object.lentGeneration.load(ordering: .relaxed)
            contract = state.contract
            ownSpace = state.space?.share()
            guard let files = state.files?.share(), let directories = state.directories?.share(),
                  let limits = state.limits?.share()
            else { panic("a thread of a process that has exited looks for what it has") }
            ownFile = FileCaller(state.credential.share(), limits, files, directories)
        }
    }

    /// Gives all of it back. The thread is in the kernel's memory, or its process keeps the
    /// memory until it is.
    mutating func empty(_ context: inout Sleepable) {
        ownFile.take()?.end(&context)
        ownSpace.take()?.end(&context)
    }
}

extension Process {
    /// After a change of the process's memory, descriptor table, directories, limits,
    /// credential or contract: each of its threads takes them anew at its next call. Whoever
    /// puts another memory or table in the place of the old one has gathered the threads.
    public borrowing func lentHasChanged(_ state: inout ProcessState) {
        precondition(state.cellKey == serial, "a process is changed with another's lock")
        // Releasing: pairs with `Caller.refresh`.
        lentGeneration.wrappingAdd(1, ordering: .releasing)
    }
}
