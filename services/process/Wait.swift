// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation

// `wait4`, `wait6` and `waitid` as one operation (docs/lld/process-lifecycle.md, Wait).

/// Waits for a child of `process`, the running one, and fills `report`. False with `WNOHANG`
/// when a child fits and none has anything to report. `EINVAL`, `ECHILD`, or the wait is
/// interrupted. The caller copies the report out after this returns: if that fails, the zombie
/// is gone, as on stock.
@inline(never) public func waitForChild(
    of process: borrowing Ref<Process>, _ selection: WaitSelection, _ options: WaitOptions,
    _ report: inout ChildReport, _ context: inout Sleepable
) throws(Failure) -> Bool {
    do throws(Errno) { try ProcessTree.check(options) } catch { throw .errno(error) }
    var wanted = selection
    var isResolved = false
    var collected: Ref<Process>? = nil
    var look = WaitLook.noChild
    do throws(WaitEnd) {
        let _: Bool = try processTree.value.wait(
            on: process.object.children, &context, reason: "wait", deadline: nil, endsFor: .signals
        ) { tree, spinning in
            let waiter = ProcessRef(process, &tree)
            if !isResolved {
                wanted = tree.resolve(wanted, for: waiter)
                isResolved = true
            }
            look = tree.look(waiter, wanted, options, &report, &spinning)
            if look == .nothing && !options.contains(.noHang) { return nil }
            if let taken = tree.collected.take() { collected = consume taken }
            return true
        }
    } catch {
        guard case .interrupted(let restart) = error else { panic("a wait without a deadline times out") }
        throw .interrupted(restart: restart)
    }
    // The tree's reference, after the lock.
    _ = consume collected
    if look == .noChild { throw .errno(.ECHILD) }
    return look == .found
}
