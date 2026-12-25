// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// Something that an action is done to.
public protocol ProtectedObject: ~Copyable {
    /// Which object this is: the same as long as it lives, and no other's meanwhile. Its
    /// address, as a rule.
    var identity: UInt { get }
}

/// An object with an owner, a group and a mode, such as a vnode.
public protocol FileObject: ProtectedObject, ~Copyable {
    var fileAttributes: FileAttributes { get }
}

/// Something that needs permission.
public protocol ProtectedAction {
    associatedtype Object: ProtectedObject, ~Copyable
    /// The base rule. Only `authorize` calls it, which will ask jails and MAC policies too.
    func checkBaseRule(_ credential: borrowing Credential, on object: borrowing Object) throws(Errno)
}

/// Proof that the action may be done. An operation that needs permission takes it, consuming,
/// so a path that leaves the check out does not compile.
public struct Authorized<Action: ProtectedAction>: ~Copyable {
    /// What was allowed, for an operation that must see how much.
    public let action: Action
    #if KANE_DEBUG
    private let identity: UInt
    #endif

    fileprivate init(_ action: Action, identity: UInt) {
        self.action = action
        #if KANE_DEBUG
        self.identity = identity
        #endif
    }

    /// Whether `object` is the one that this was made for. Only a debug build knows, and any
    /// other says yes.
    public borrowing func isFor(_ object: borrowing Action.Object) -> Bool {
        #if KANE_DEBUG
        identity == object.identity
        #else
        true
        #endif
    }
}

/// The one place that decides.
public func authorize<A: ProtectedAction>(
    _ action: A, _ credential: borrowing Credential, on object: borrowing A.Object
) throws(Errno) -> Authorized<A> {
    try action.checkBaseRule(credential, on: object)
    return Authorized(action, identity: object.identity)
}

/// To search a directory for a name.
public struct Search<Object: FileObject & ~Copyable>: ProtectedAction {
    public init() {}
    public func checkBaseRule(_ credential: borrowing Credential, on object: borrowing Object) throws(Errno) {
        try checkAccess(.execute, to: object.fileAttributes, by: credential)
    }
}

/// To use a file in the ways of `mode`.
public struct Access<Object: FileObject & ~Copyable>: ProtectedAction {
    public let mode: AccessMode
    public init(_ mode: AccessMode) { self.mode = mode }
    public func checkBaseRule(_ credential: borrowing Credential, on object: borrowing Object) throws(Errno) {
        try checkAccess(mode, to: object.fileAttributes, by: credential)
    }
}

/// What a privilege is used on, when that is no object in particular.
public struct TheSystem: ProtectedObject {
    public init() {}
    public var identity: UInt { 0 }
}

/// To do what a named privilege allows.
public struct UsePrivilege: ProtectedAction {
    public let privilege: Privilege
    public init(_ privilege: Privilege) { self.privilege = privilege }
    public func checkBaseRule(_ credential: borrowing Credential, on object: borrowing TheSystem) throws(Errno) {
        try credential.check(privilege)
    }
}

extension ProtectedAction {
    /// `authorize(.search(), credential, on: directory)`.
    public static func search<O: ~Copyable>() -> Self where Self == Search<O> { Search() }
    public static func access<O: ~Copyable>(_ mode: AccessMode) -> Self where Self == Access<O> { Access(mode) }
    public static func privilege(_ privilege: Privilege) -> Self where Self == UsePrivilege { UsePrivilege(privilege) }
}
