// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security

/// A name, and the place where it is or goes, which the change uses up.
struct NameAndPlace: ~Copyable, ~Escapable {
    let name: Name
    private var place: Place?

    @_lifetime(copy name)
    init(_ name: Name, _ place: consuming Place) {
        self.name = name
        self.place = consume place
    }

    mutating func takePlace() -> Place {
        guard let place = place.take() else { panic("a place is used twice") }
        return place
    }
}

/// What a new symbolic link is made of.
struct NewLink: ~Copyable, ~Escapable {
    let new: NewNode
    let text: RawSpan
    @_lifetime(copy text)
    init(_ new: NewNode, _ text: RawSpan) {
        self.new = new
        self.text = text
    }
}

/// A node that nobody has yet, without its type.
struct MadeVnode: ~Copyable {
    let kind: VnodeKind
    private let node: Erased
    init(_ kind: VnodeKind, _ node: consuming Erased) {
        self.kind = kind
        self.node = node
    }
    consuming func takeNode() -> Erased { node }
}

/// The functions of one filesystem, without its types.
struct FileSystemFunctions: BitwiseCopyable {
    typealias Change<Data: ~Copyable & ~Escapable, More: ~Copyable & ~Escapable, Result: ~Copyable>
        = ChangingMethod<LockedVnode, Data, More, Result, Refusal>
    typealias Read<Data: ~Copyable & ~Escapable, More: ~Copyable & ~Escapable, Result: ~Copyable>
        = Method<LockedVnode, Data, More, Result, Refusal>

    let lookup: Read<Name, Void, UInt64>
    let attributes: LookMethod<LockedVnode, Void, FileAttributes, Never>
    let status: Read<Void, Void, FileStatus>
    let readLink: Read<MutableRawSpan, Void, Int>
    let readDirectory: Read<DirectoryEntries, UInt64, Bool>
    let read: Read<DataMover, UInt64, Void>
    let limit: LookMethod<LockedVnode, PathLimit, Int64, Refusal>
    let device: LookMethod<LockedVnode, Void, DeviceOpener?, Refusal>
    let memory: LookMethod<LockedVnode, Void, Ref<MemoryObject>?, Refusal>

    let find: Change<Name, Purpose, Found>
    let create: Change<NameAndPlace, NewNode, Use<Vnode>>
    let makeLink: Change<NameAndPlace, NewLink, Use<Vnode>>
    let link: Change<NameAndPlace, LockedVnode, Void>
    let remove: Change<NameAndPlace, LockedVnode, Void>
    let removeDirectory: Change<NameAndPlace, LockedVnode, Void>
    let rename: ChangingMethod<RenameSet, NameAndPlace, NameAndPlace, Void, Refusal>
    let settle: Change<Void, Void, Void>
    let setStatus: Change<StatusChange, Void, Void>
    let write: Change<DataMover, UInt64, Void>
    let truncate: Change<UInt64, Void, Void>
    let synchronise: Change<Bool, Void, Void>

    let needsLastUse: LookMethod<LockedVnode, Void, Bool, Never>
    let lastUse: Change<Void, Void, Fate>
    let reclaim: ChangingMethod<LockedVnode, Void, Void, Void, Never>

    let node: Method<Mount, UInt64, Void, MadeVnode, Refusal>
    let beforeRetry: Method<Mount, Retry, Void, Void, Never>
    let root: LookMethod<Mount, Void, UInt64, Never>
    let statistics: Method<Mount, Void, Void, VolumeStatistics, Refusal>
    let synchroniseAll: Method<Mount, Void, Void, Void, Refusal>
    let unmount: Method<Mount, Void, Void, Void, Never>

    init<F: FileSystem>(_: F.Type) {
        lookup = Method { (directory, name, _, context) throws(Refusal) in
            try directory.with(F.self) { (directory) throws(Refusal) in try F.lookup(directory, name, &context) }
        }
        attributes = LookMethod { file, _ in file.with(F.self) { file in F.attributes(file) } }
        status = Method { (file, _, _, context) throws(Refusal) in
            try file.with(F.self) { (file) throws(Refusal) in try F.status(file, &context) }
        }
        readLink = Method { (link, into, _, context) throws(Refusal) in
            try link.with(F.self) { (link) throws(Refusal) in try F.readLink(link, &into, &context) }
        }
        readDirectory = Method { (directory, entries, cookie, context) throws(Refusal) in
            try directory.with(F.self) { (directory) throws(Refusal) in
                try F.readDirectory(directory, from: cookie, &entries, &context)
            }
        }
        read = Method { (file, data, at, context) throws(Refusal) in
            try file.with(F.self) { (file) throws(Refusal) in try F.read(file, at: at, &data, &context) }
        }
        limit = LookMethod { (file, limit) throws(Refusal) in
            try file.with(F.self) { (file) throws(Refusal) in try F.limit(file, limit) }
        }

        memory = LookMethod { (file, _) throws(Refusal) in
            try file.with(F.self) { (file) throws(Refusal) in try F.memory(file) }
        }
        device = LookMethod { (file, _) throws(Refusal) in
            try file.with(F.self) { (file) throws(Refusal) in try F.device(file) }
        }

        find = ChangingMethod { (directory, name, purpose, context) throws(Refusal) in
            try directory.withChange(F.self) { (directory) throws(Refusal) in
                try F.find(&directory, name, for: purpose, &context)
            }
        }
        create = ChangingMethod { (directory, name, new, context) throws(Refusal) in
            try directory.withChange(F.self) { (directory) throws(Refusal) in
                let place = name.takePlace()
                return try F.create(&directory, name.name, at: place, new, &context)
            }
        }
        makeLink = ChangingMethod { (directory, name, link, context) throws(Refusal) in
            try directory.withChange(F.self) { (directory) throws(Refusal) in
                let place = name.takePlace()
                return try F.makeLink(&directory, name.name, at: place, link.new, text: link.text, &context)
            }
        }
        link = ChangingMethod { (directory, name, file, context) throws(Refusal) in
            try directory.withChange(F.self) { (directory) throws(Refusal) in
                try file.withChange(F.self) { (file) throws(Refusal) in
                    let place = name.takePlace()
                    try F.link(&directory, name.name, at: place, &file, &context)
                }
            }
        }
        remove = ChangingMethod { (directory, name, file, context) throws(Refusal) in
            try directory.withChange(F.self) { (directory) throws(Refusal) in
                try file.withChange(F.self) { (file) throws(Refusal) in
                    let place = name.takePlace()
                    try F.remove(&directory, name.name, at: place, &file, &context)
                }
            }
        }
        removeDirectory = ChangingMethod { (parent, name, directory, context) throws(Refusal) in
            try parent.withChange(F.self) { (parent) throws(Refusal) in
                try directory.withChange(F.self) { (directory) throws(Refusal) in
                    let place = name.takePlace()
                    try F.removeDirectory(&parent, name.name, at: place, &directory, &context)
                }
            }
        }
        rename = ChangingMethod { (nodes, from, to, context) throws(Refusal) in
            let source = from.takePlace(), target = to.takePlace()
            try F.rename(&nodes, from.name, at: source, to.name, at: target, &context)
        }
        settle = ChangingMethod { (directory, _, _, context) throws(Refusal) in
            try directory.withChange(F.self) { (directory) throws(Refusal) in try F.settle(&directory, &context) }
        }
        setStatus = ChangingMethod { (file, change, _, context) throws(Refusal) in
            try file.withChange(F.self) { (file) throws(Refusal) in try F.setStatus(&file, change, &context) }
        }
        write = ChangingMethod { (file, data, at, context) throws(Refusal) in
            try file.withChange(F.self) { (file) throws(Refusal) in try F.write(&file, at: at, &data, &context) }
        }
        truncate = ChangingMethod { (file, size, _, context) throws(Refusal) in
            try file.withChange(F.self) { (file) throws(Refusal) in try F.truncate(&file, to: size, &context) }
        }
        synchronise = ChangingMethod { (file, dataOnly, _, context) throws(Refusal) in
            try file.withChange(F.self) { (file) throws(Refusal) in
                try F.synchronise(&file, dataOnly: dataOnly, &context)
            }
        }

        needsLastUse = LookMethod { file, _ in file.with(F.self) { file in F.needsLastUse(file) } }
        lastUse = ChangingMethod { (file, _, _, context) throws(Refusal) in
            try file.withChange(F.self) { (file) throws(Refusal) in try F.lastUse(&file, &context) }
        }
        reclaim = ChangingMethod { file, _, _, context in
            file.withChange(F.self) { file in F.reclaim(&file, &context) }
        }

        node = Method { (mount, id, _, context) throws(Refusal) in
            try F.node(mount, mount[volumeOf: F.self], id, &context).erased()
        }
        beforeRetry = Method { mount, work, _, context in F.beforeRetry(mount, mount[volumeOf: F.self], work, &context) }
        root = LookMethod { mount, _ in F.root(mount[volumeOf: F.self]) }
        statistics = Method { (mount, _, _, context) throws(Refusal) in
            try F.statistics(mount[volumeOf: F.self], &context)
        }
        synchroniseAll = Method { (mount, _, _, context) throws(Refusal) in
            try F.synchroniseAll(mount, mount[volumeOf: F.self], &context)
        }
        unmount = Method { mount, _, _, context in F.unmount(mount[volumeOf: F.self], &context) }
    }
}

/// A filesystem that can be mounted. It is made in the module that has the filesystem, since
/// types are told apart by what that module knows of them (`TypeKey`).
public struct FileSystemType: Counted, ~Copyable {
    public let references = RefCount()
    /// Stock's name of it, as `mount -t` says.
    public let name: StaticString
    let functions: FileSystemFunctions

    public init<F: FileSystem>(_: F.Type) {
        name = F.name
        functions = FileSystemFunctions(F.self)
    }
}
