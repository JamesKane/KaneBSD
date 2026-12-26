// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security

/// Where a process stands in the file tree: stock's `pwddesc`. Shared after `rfork` without
/// `RFFDG`, and else copied by `fork`.
public struct Directories: ~Copyable, Used {
    struct State: ~Copyable {
        /// Nil once the last use has gone.
        var root: Use<Vnode>?
        var current: Use<Vnode>?
        /// Above which `..` does not lead, whatever `chroot` says. Nil outside a jail.
        var jailRoot: Use<Vnode>?
        /// The twelve bits of permissions, as stock's `ALLPERMS`.
        var creationMask: UInt16
    }

    public let references = RefCount()
    public let uses = UseCount()
    let state: SpinLock<State>

    public init(root: consuming Use<Vnode>, current: consuming Use<Vnode>, creationMask: UInt16 = 0o022) {
        state = SpinLock(State(root: root, current: current, jailRoot: nil, creationMask: creationMask))
    }

    /// The child's own, for `fork`: the same directories. With `keepsMask` the creation mask
    /// too, and else the one that everything starts with: stock's `pdcopy` and `pdinit`.
    /// `ENOMEM`.
    public borrowing func copy(keepsMask: Bool, _ context: inout Sleepable) throws(Errno) -> Use<Directories> {
        // Each vnode goes into the copy by itself, so none is on the stack with another.
        var root: Use<Vnode>? = root(&context)
        var current: Use<Vnode>? = current(&context)
        var jailRoot: Use<Vnode>? = jailRoot(&context)
        let mask = keepsMask ? creationMask(&context) : 0o022
        guard let made = Ref(Directories(root: root.take()!, current: current.take()!, creationMask: mask)) else {
            throw .ENOMEM
        }
        let old = made.object.state.withLock(&context) { state, _ in exchange(&state.jailRoot, with: jailRoot.take()) }
        _ = consume old
        return Use(new: made)
    }

    public static func giveBackLast(_ directories: consuming Ref<Directories>, _ context: inout Sleepable) {
        let ended = directories.object.state.withLock(&context) { (state, spinning) -> State? in
            if !directories.object.uses.giveBack(&spinning) { return nil }
            return exchange(&state, with: State(root: nil, current: nil, jailRoot: nil, creationMask: 0))
        }
        guard var ended = consume ended else { return }
        ended.current.take()?.end(&context)
        ended.jailRoot.take()?.end(&context)
        ended.root.take()?.end(&context)
    }

    /// A use of each for a walk, so that a `chdir` of another thread does not disturb it.
    public borrowing func root(_ context: inout Sleepable) -> Use<Vnode> {
        state.withLock(&context) { state, _ in state.root.share() }
    }
    public borrowing func current(_ context: inout Sleepable) -> Use<Vnode> {
        state.withLock(&context) { state, _ in state.current.share() }
    }
    /// Nil outside a jail.
    public borrowing func jailRoot(_ context: inout Sleepable) -> Use<Vnode>? {
        state.withLock(&context) { state, _ -> Use<Vnode>? in
            switch state.jailRoot {
            case .some(let root): return root.share()
            case .none: return nil
            }
        }
    }

    /// `chdir`: the caller has looked that it is a directory that may be searched.
    public borrowing func setCurrent(_ new: consuming Use<Vnode>, _ context: inout Sleepable) {
        var new: Use<Vnode>? = new
        let old = state.withLock(&context) { state, _ in exchange(&state.current, with: new.take()) }
        old?.end(&context)
    }

    /// `chroot`: as above. The first one is also where `..` stops, as stock's `pwd_jdir`.
    public borrowing func setRoot(_ new: consuming Use<Vnode>, _ context: inout Sleepable) {
        var jail: Use<Vnode>? = new.share()
        var new: Use<Vnode>? = new
        var spare: Use<Vnode>? = nil
        let old = state.withLock(&context) { state, _ -> Use<Vnode>? in
            var isJailed = false
            switch state.jailRoot {
            case .some: isJailed = true
            case .none: break
            }
            if isJailed { spare = jail.take() } else { state.jailRoot = jail.take() }
            return exchange(&state.root, with: new.take())
        }
        old?.end(&context)
        spare.take()?.end(&context)
    }

    /// `umask`. Returns the old one.
    public borrowing func setCreationMask(_ mask: UInt16, _ context: inout Sleepable) -> UInt16 {
        state.withLock(&context) { state, _ in exchange(&state.creationMask, with: mask & 0o7777) }
    }
    public borrowing func creationMask(_ context: inout Sleepable) -> UInt16 {
        state.withLock(&context) { state, _ in state.creationMask }
    }
}

extension Optional where Wrapped == Use<Vnode> {
    /// Another use of a directory that is there as long as its `Directories` is used.
    fileprivate borrowing func share() -> Use<Vnode> {
        switch self {
        case .some(let vnode): return vnode.share()
        case .none: panic("the directories of a process that has none")
        }
    }
}
