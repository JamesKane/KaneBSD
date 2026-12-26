// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// Who may see a process, and who may signal it: stock's `cr_cansee` and `cr_cansignal`, with
// `p_cansignal`'s rules before them. Jails and MAC policies will take away and give here.

/// What these rules see of the process that is asked about.
public struct OtherProcess: ProtectedObject {
    public let identity: UInt
    public let realUser: UInt32
    public let savedUser: UInt32
    public let realGroup: UInt32
    /// Stock's `P_SUGID`.
    public let hasChangedIdentity: Bool
    public let isSameSession: Bool
    /// It is the caller's own.
    public let isItself: Bool

    public init(
        identity: UInt, of credential: borrowing Credential, hasChangedIdentity: Bool, isSameSession: Bool,
        isItself: Bool
    ) {
        self.identity = identity
        realUser = credential.realUser
        savedUser = credential.savedUser
        realGroup = credential.realGroup
        self.hasChangedIdentity = hasChangedIdentity
        self.isSameSession = isSameSession
        self.isItself = isItself
    }
}

/// Stock's switches, at its defaults until there are sysctls.
struct ProcessPolicy: BitwiseCopyable {
    /// `security.bsd.see_other_uids` and `see_other_gids`.
    var seesOtherUsers = true
    var seesOtherGroups = true
    /// `kern.conservative_signals`.
    var conservativeSignals = true
}

/// Stock's `cr_bsd_visible`: `ESRCH`, as if it were not there.
private func checkVisible(
    _ other: OtherProcess, by credential: borrowing Credential, _ policy: ProcessPolicy
) throws(Errno) {
    let mine = credential.realUser
    if !policy.seesOtherUsers && mine != other.realUser && !credential.mayUse(.PRIV_SEEOTHERUIDS) { throw .ESRCH }
    if !policy.seesOtherGroups && !credential.isMember(of: other.realGroup)
        && !credential.mayUse(.PRIV_SEEOTHERGIDS) {
        throw .ESRCH
    }
}

/// To see that a process is there, and what group and session it is in: stock's `p_cansee`.
public struct SeeProcess: ProtectedAction {
    public init() {}
    public func checkBaseRule(_ credential: borrowing Credential, on other: borrowing OtherProcess) throws(Errno) {
        try check(credential, on: other, ProcessPolicy())
    }
    func check(
        _ credential: borrowing Credential, on other: borrowing OtherProcess, _ policy: ProcessPolicy
    ) throws(Errno) {
        let target = copy other
        if target.isItself { return }
        try checkVisible(target, by: credential, policy)
    }
}

/// To change how a process is scheduled: stock's `p_cansched`. `ESRCH`, `EPERM`.
public struct ScheduleProcess: ProtectedAction {
    public init() {}
    public func checkBaseRule(_ credential: borrowing Credential, on other: borrowing OtherProcess) throws(Errno) {
        try check(credential, on: other, ProcessPolicy())
    }
    func check(
        _ credential: borrowing Credential, on other: borrowing OtherProcess, _ policy: ProcessPolicy
    ) throws(Errno) {
        let target = copy other
        if target.isItself { return }
        try checkVisible(target, by: credential, policy)
        if credential.realUser != target.realUser && credential.user != target.realUser {
            try credential.check(.PRIV_SCHED_DIFFCRED)
        }
    }
}

/// To send a signal to a process, or with number 0 to ask whether one could: stock's
/// `p_cansignal`. `ESRCH`, `EPERM`.
public struct SendSignal: ProtectedAction {
    public let number: Int32
    public init(_ number: Int32) { self.number = number }

    public func checkBaseRule(_ credential: borrowing Credential, on other: borrowing OtherProcess) throws(Errno) {
        try check(credential, on: other, ProcessPolicy())
    }

    func check(
        _ credential: borrowing Credential, on other: borrowing OtherProcess, _ policy: ProcessPolicy
    ) throws(Errno) {
        let target = copy other
        if target.isItself { return }
        // Those of one session may always let each other go on.
        if number == 19 && target.isSameSession { return }
        try checkVisible(target, by: credential, policy)
        if policy.conservativeSignals && target.hasChangedIdentity {
            switch number {
            // 0, and those of job and terminal control, with `SIGKILL`, `SIGTERM`, `SIGALRM`,
            // `SIGHUP`, `SIGINT`, `SIGUSR1` and `SIGUSR2`.
            case 0, 1, 2, 9, 14, 15, 17, 18, 21, 22, 30, 31: break
            default: try credential.check(.PRIV_SIGNAL_SUGID)
            }
        }
        if credential.realUser != target.realUser && credential.realUser != target.savedUser
            && credential.user != target.realUser && credential.user != target.savedUser {
            try credential.check(.PRIV_SIGNAL_DIFFCRED)
        }
    }
}
