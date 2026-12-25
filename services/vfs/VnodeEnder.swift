// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation

// The thread that does the last uses that were put off (docs/lld/vnode-layer.md, A vnode's
// life). It waits for no lock of a vnode and no write section: what it cannot have, it tries
// again 100 ms later.

private struct Signal: Waitable, ~Copyable {
    typealias Threads = KernelWorld
    var isDue = false
    let waiters = WaitList()
}

private let signal = Late<SpinLock<Signal>>()

func wakeVnodeEnder(_ context: inout Sleepable) {
    signal.value.withLock(&context) { signal, spinning in
        signal.isDue = true
        signal.waiters.wakeAll(&spinning)
    }
}

private struct VnodeEnding: ThreadBody {
    struct Nothing: Counted, ~Copyable {
        let references = RefCount()
    }
    static func run(_ nothing: consuming Ref<Nothing>, _ context: inout Sleepable) {
        _ = consume nothing
        while true {
            do throws(Errno) {
                try signal.value.wait(&context, reason: "vnodes", deadline: nil) { signal, _ -> Void? in
                    if !signal.isDue { return nil }
                    signal.isDue = false
                    return ()
                }
            } catch {
                panic("a wait without a deadline has timed out")
            }
            while pass(&context) {
                sleepThread(until: platform.value.now() &+ platform.value.frequency / 10, &context)
            }
        }
    }

    /// Once over every mount. True if something is left.
    static func pass(_ context: inout Sleepable) -> Bool {
        var before = UInt64.max
        var isLeft = false
        while let mount = mountTable.value.next(before: &before, &context) {
            mount.object.endPutOff(.ender, &context)
            if mount.object.inNames(&context, { names, _ in names.putOffCount != 0 }) { isLeft = true }
        }
        return isLeft
    }
}

func startVnodeEnder(_ context: inout Sleepable) throws(Errno) {
    try signal.start(SpinLock(Signal()))
    guard let nothing = Ref(VnodeEnding.Nothing()) else { throw .ENOMEM }
    let thread = try spawn(VnodeEnding.self, nothing, "vnode ender", priority: 88, &context)
    _ = consume thread
}
