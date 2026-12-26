// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Security

// A process's descriptors (docs/lld/vnode-layer.md, Open files): numbered slots, each with a
// use of an open file, its flags and what may be done with it. One spin lock, held for a
// look-up or a change of slots and never over an end of a file: the slot is taken out, and the
// file ended with nothing held.

/// The codes that `cap_ioctls_limit` left. It never changes: a new limit is another list.
struct IoctlList: Counted, ~Copyable {
    let references = RefCount()
    let codes: Table<UInt64>

    borrowing func contains(_ code: UInt64) -> Bool {
        for index in 0..<codes.count where codes[index] == code { return true }
        return false
    }
}

enum IoctlLimit: ~Copyable {
    case all, none
    case list(Ref<IoctlList>)

    borrowing func share() -> IoctlLimit {
        switch self {
        case .all: return .all
        case .none: return .none
        case .list(let list): return .list(list.share())
        }
    }

    borrowing func allows(_ code: UInt64) -> Bool {
        switch self {
        case .all: return true
        case .none: return false
        case .list(let list): return list.object.contains(code)
        }
    }
}

struct Slot: ~Copyable {
    var file: Use<File>
    var flags = DescriptorFlags.none
    var rights = CapabilityRights.all
    var ioctls = IoctlLimit.all
    var fcntls = FcntlRights.all

    /// For `dup` and `fork`: the same file, rights and limits.
    borrowing func copy(_ flags: DescriptorFlags) -> Slot {
        Slot(file: file.share(), flags: flags | (self.flags & .resolveBeneath), rights: rights, ioctls: ioctls.share(),
             fcntls: fcntls)
    }
}

/// What `place` gives. The file is for the caller to end.
public struct StartingPlace: ~Copyable {
    public var file: Use<File>?
    public let flags: DescriptorFlags
    public var allowances: Allowances?
    init(file: consuming Use<File>, flags: DescriptorFlags, allowances: consuming Allowances) {
        self.file = consume file
        self.flags = flags
        self.allowances = consume allowances
    }
}

/// What a descriptor allows.
public struct Allowances: ~Copyable {
    public let rights: CapabilityRights
    let ioctls: IoctlLimit
    let fcntls: FcntlRights
    /// Stock's: a lookup beneath a descriptor that allows less than everything stays beneath.
    public var isLimited: Bool {
        if rights != .all || fcntls != .all { return true }
        switch ioctls {
        case .all: return false
        case .none: return true
        case .list: return true
        }
    }
}

/// Stock's limit of `cap_ioctls_limit`.
private var mostIoctls: Int { 256 }

/// Stock's `struct filedesc`.
public struct DescriptorTable: ~Copyable, Used {
    public let references = RefCount()
    public let uses = UseCount()
    let slots: SpinLock<Slots<Slot>>

    /// `ENOMEM`.
    public init() throws(Errno) { slots = SpinLock(Slots(table: try SlotTable())) }

    /// Closes every file, with the context of whoever ended it.
    public static func giveBackLast(_ table: consuming Ref<DescriptorTable>, _ context: inout Sleepable) {
        let isLast = table.object.slots.withLock(&context) { _, spinning in table.object.uses.giveBack(&spinning) }
        if !isLast { return }
        var next = 0
        while let slot = table.object.takeNext(from: &next, .none, &context) { end(slot, &context) }
    }

    /// How many descriptors are open: `getrlimitusage`.
    public borrowing func openCount(_ context: inout Sleepable) -> Int {
        slots.withLock(&context) { slots, _ in
            var count = 0
            var next = 0
            while let index = slots.table.nextTaken(from: next) {
                next = index + 1
                count += 1
            }
            return count
        }
    }

    // MARK: Look-up

    /// A use of the file of a descriptor, which the caller ends. `EBADF`, and `ENOTCAPABLE`
    /// without the rights.
    public borrowing func file(
        _ descriptor: Descriptor, _ needed: CapabilityRights, _ context: inout Sleepable
    ) throws(Errno) -> Use<File> {
        try withSlot(descriptor, &context) { (slot) throws(Errno) -> Use<File> in
            try slot.rights.require(needed)
            return slot.file.share()
        }
    }

    /// For `ioctl`: `CAP_IOCTL` and the code allowed, and the file open to read or write.
    public borrowing func file(
        _ descriptor: Descriptor, control code: ControlCode, _ context: inout Sleepable
    ) throws(Errno) -> Use<File> {
        try withSlot(descriptor, &context) { (slot) throws(Errno) -> Use<File> in
            try slot.rights.require(.CAP_IOCTL)
            if !slot.ioctls.allows(UInt64(code.rawValue)) { throw .ENOTCAPABLE }
            if !slot.file.object.mode.contains(.read) && !slot.file.object.mode.contains(.write) { throw .EBADF }
            return slot.file.share()
        }
    }

    /// For `F_GETFL`, `F_SETFL` and the owner's two.
    public borrowing func file(
        _ descriptor: Descriptor, command: FcntlRights, _ context: inout Sleepable
    ) throws(Errno) -> Use<File> {
        try withSlot(descriptor, &context) { (slot) throws(Errno) -> Use<File> in
            try slot.rights.require(.CAP_FCNTL)
            if !slot.fcntls.contains(command) { throw .ENOTCAPABLE }
            return slot.file.share()
        }
    }

    // MARK: Entering

    /// Enters a file that is open into the lowest free slot, from `minimum` on. `limit` is
    /// `RLIMIT_NOFILE`: `EMFILE` at it, `ENOMEM`. On an error the use has ended.
    public borrowing func enter(
        _ file: consuming Use<File>, _ flags: DescriptorFlags, limit: Int, minimum: Int = 0,
        _ context: inout Sleepable
    ) throws(Errno) -> Descriptor {
        var entry: Slot? = Slot(file: file, flags: flags)
        do throws(Errno) {
            return try putLowest(&entry, from: minimum, limit: limit, &context)
        } catch {
            if let slot = entry.take() { Self.end(slot, &context) }
            throw error
        }
    }

    private borrowing func putLowest(
        _ entry: inout Slot?, from minimum: Int, limit: Int, _ context: inout Sleepable
    ) throws(Errno) -> Descriptor {
        while true {
            var grow = 0
            var placed = -1
            slots.withLock(&context) { slots, _ in
                let index = slots.table.lowestFree(from: minimum)
                if index >= limit { return }
                if index >= slots.table.capacity {
                    grow = slots.table.grown(toHold: index, limit: limit)
                    return
                }
                if let old = slots.table.put(entry.take()!, at: index) {
                    _ = consume old
                    panic("a free slot has a file")
                }
                placed = index
            }
            if placed >= 0 { return Descriptor(Int32(placed)) }
            if grow == 0 { throw .EMFILE }
            try self.grow(to: grow, &context)
        }
    }

    /// The memory is taken, and the old given back, with no lock held. Whoever comes back
    /// looks again: others may have grown it, or taken the slot.
    private borrowing func grow(to capacity: Int, _ context: inout Sleepable) throws(Errno) {
        var room: Table<Slot?>? = try SlotTable<Slot>.room(capacity)
        let old: Table<Slot?> = slots.withLock(&context) { slots, _ in slots.table.adopt(room.take()!) }
        _ = consume old
    }

    // MARK: Opening by way of a descriptor

    /// The file of a descriptor with what the descriptor allows, for a walk that starts there:
    /// a file opened beneath it gets the same. **All of it is from one look.** Between two,
    /// another thread could put a descriptor that allows more under the same number, and what
    /// is opened beneath the first would get the rights of the second.
    public borrowing func place(
        _ descriptor: Descriptor, _ needed: CapabilityRights, _ context: inout Sleepable
    ) throws(Errno) -> StartingPlace {
        try withSlot(descriptor, &context) { (slot) throws(Errno) -> StartingPlace in
            try slot.rights.require(needed)
            return StartingPlace(
                file: slot.file.share(), flags: slot.flags,
                allowances: Allowances(rights: slot.rights, ioctls: slot.ioctls.share(), fcntls: slot.fcntls))
        }
    }

    /// `enter`, with what another descriptor allowed.
    public borrowing func enter(
        _ file: consuming Use<File>, _ flags: DescriptorFlags, as allowed: consuming Allowances, limit: Int,
        _ context: inout Sleepable
    ) throws(Errno) -> Descriptor {
        var entry: Slot? = Slot(file: file, flags: flags, rights: allowed.rights, ioctls: allowed.ioctls.share(),
                                fcntls: allowed.fcntls)
        do throws(Errno) {
            return try putLowest(&entry, from: 0, limit: limit, &context)
        } catch {
            if let slot = entry.take() { Self.end(slot, &context) }
            throw error
        }
    }

    /// `open` of `/dev/fd/N` (stock's `dupfdopen`): a copy of N, if what it is opened for
    /// covers `wanted`. `EBADF`, `EACCES`, `EMFILE`, `ENOMEM`.
    public borrowing func duplicate(
        forOpen descriptor: Descriptor, _ wanted: OpenMode, _ flags: DescriptorFlags, limit: Int,
        _ context: inout Sleepable
    ) throws(Errno) -> Descriptor {
        var entry: Slot? = try withSlot(descriptor, &context) { (slot) throws(Errno) -> Slot in
            let asked = wanted & (.read | .write)
            if !slot.file.object.mode.contains(asked) { throw .EACCES }
            return slot.copy(flags)
        }
        do throws(Errno) {
            return try putLowest(&entry, from: 0, limit: limit, &context)
        } catch {
            if let slot = entry.take() { Self.end(slot, &context) }
            throw error
        }
    }

    /// Whether any descriptor is a directory, which `chroot` refuses.
    public borrowing func holdsDirectory(_ context: inout Sleepable) -> Bool {
        var next = 0
        while true {
            var found: Use<File>? = nil
            var from = next
            slots.withLock(&context) { slots, _ in
                guard let index = slots.table.nextTaken(from: from) else { return }
                from = index + 1
                slots.table.with(index) { slot in found = slot.file.share() }
            }
            next = from
            guard let file = found.take() else { return false }
            var vnode: Use<Vnode>? = file.vnodeUse()
            var isDirectory = false
            switch vnode {
            case .some(let vnode): isDirectory = vnode.object.kind == .directory
            case .none: break
            }
            vnode.take()?.end(&context)
            file.end(&context)
            if isDirectory { return true }
        }
    }

    // MARK: dup

    /// `dup`, and `F_DUPFD` with `minimum`: the lowest free slot from there. `EBADF`, `EINVAL`
    /// for a minimum out of range, `EMFILE`, `ENOMEM`.
    public borrowing func duplicate(
        _ descriptor: Descriptor, minimum: Int = 0, _ flags: DescriptorFlags = .none, limit: Int,
        _ context: inout Sleepable
    ) throws(Errno) -> Descriptor {
        if descriptor.rawValue < 0 { throw .EBADF }
        if minimum < 0 || minimum >= limit { throw .EINVAL }
        var entry: Slot? = try withSlot(descriptor, &context) { (slot) throws(Errno) -> Slot in slot.copy(flags) }
        do throws(Errno) {
            return try putLowest(&entry, from: minimum, limit: limit, &context)
        } catch {
            if let slot = entry.take() { Self.end(slot, &context) }
            throw error
        }
    }

    /// `dup2`, `F_DUP2FD` and `dup3`: what `target` had is closed, in one step with the entry.
    /// `EBADF`, `ENOMEM`. Onto itself nothing happens but that the flags are added.
    public borrowing func duplicate(
        _ descriptor: Descriptor, onto target: Descriptor, _ flags: DescriptorFlags = .none, limit: Int,
        _ context: inout Sleepable
    ) throws(Errno) -> Descriptor {
        let index = Int(target.rawValue)
        if descriptor.rawValue < 0 || index < 0 || index >= limit { throw .EBADF }
        while true {
            var grow = 0
            var replaced: Slot? = nil
            var isOpen = false
            slots.withLock(&context) { slots, _ in
                let entry: Slot? = slots.table.with(Int(descriptor.rawValue)) { slot in slot.copy(flags) }
                guard let new = consume entry else { return }
                isOpen = true
                if descriptor == target {
                    slots.table.change(index) { slot in slot.flags = slot.flags | flags }
                    // The copy's use is not the last: the slot has one.
                    _ = consume new
                    return
                }
                if index >= slots.table.capacity {
                    grow = slots.table.grown(toHold: index, limit: limit)
                    _ = consume new
                    return
                }
                replaced = slots.table.put(new, at: index)
            }
            if !isOpen { throw .EBADF }
            if let old = replaced.take() { Self.end(old, &context) }
            if grow == 0 { return target }
            try self.grow(to: grow, &context)
        }
    }

    // MARK: close

    /// The slot is free before its use ends, so nobody finds a file that is being closed. A
    /// thread that reads from it has its own use, and goes on. `EBADF`.
    public borrowing func close(_ descriptor: Descriptor, _ context: inout Sleepable) throws(Errno) {
        let isOpen = closeSlot(slots, Int(descriptor.rawValue), &context) { slot, context in Self.end(slot, &context) }
        if !isOpen { throw .EBADF }
    }

    /// `close_range`: from `first` to `last`, both included. With flags the descriptors are
    /// only marked. `EINVAL`.
    public borrowing func closeRange(
        _ first: UInt32, _ last: UInt32, marking marks: DescriptorFlags = .none, _ context: inout Sleepable
    ) throws(Errno) {
        if last < first { throw .EINVAL }
        let end = Int(last)
        if marks != .none {
            slots.withLock(&context) { slots, _ in
                var next = Int(first)
                while let index = slots.table.nextTaken(from: next), index <= end {
                    slots.table.change(index) { slot in slot.flags = slot.flags | marks }
                    next = index + 1
                }
            }
            return
        }
        var next = Int(first)
        while let slot = takeNext(from: &next, .none, through: end, &context) { Self.end(slot, &context) }
    }

    /// `closefrom`: a number below 0 is 0.
    public borrowing func closeFrom(_ first: Int32, _ context: inout Sleepable) {
        var next = max(Int(first), 0)
        while let slot = takeNext(from: &next, .none, &context) { Self.end(slot, &context) }
    }

    /// The next slot from `next` on that has all of `flags`, taken out.
    private borrowing func takeNext(
        from next: inout Int, _ flags: DescriptorFlags, through last: Int = .max, _ context: inout Sleepable
    ) -> Slot? {
        var from = next
        let found: Slot? = slots.withLock(&context) { slots, _ -> Slot? in
            while let index = slots.table.nextTaken(from: from), index <= last {
                from = index + 1
                if slots.table.with(index, { $0.flags.contains(flags) }) == true { return slots.table.take(index) }
            }
            return nil
        }
        next = from
        return found
    }

    private static func end(_ slot: consuming Slot, _ context: inout Sleepable) {
        let file: Use<File> = slot.file
        file.end(&context)
    }

    // MARK: fork and execve

    /// A copy for a child, without what is closed on fork. A queue of events is not passed on
    /// either. `ENOMEM`.
    public borrowing func fork(_ context: inout Sleepable) throws(Errno) -> Use<DescriptorTable> {
        guard let copy = Ref(try DescriptorTable()) else { throw .ENOMEM }
        while true {
            let needed: Int = slots.withLock(&context) { slots, _ in slots.table.capacity }
            var room: Table<Slot?> = try SlotTable<Slot>.room(needed)
            // Filled under this table's lock only: the copy's is of the same rank.
            let isDone: Bool = slots.withLock(&context) { slots, _ in
                // It has grown meanwhile.
                if slots.table.capacity > needed { return false }
                Self.copy(slots.table, into: &room)
                return true
            }
            if !isDone {
                _ = consume room
                continue
            }
            var filled: Table<Slot?>? = room
            let empty: Table<Slot?> = copy.object.slots.withLock(&context) { slots, _ in
                slots.table.adopt(filled.take()!)
            }
            _ = consume empty
            return Use(new: copy)
        }
    }

    private static func copy(_ source: borrowing SlotTable<Slot>, into room: inout Table<Slot?>) {
        var next = 0
        while let index = source.nextTaken(from: next) {
            next = index + 1
            var entry: Slot? = nil
            _ = source.with(index) { slot in
                if !slot.flags.contains(.closeOnFork) && slot.file.object.kind != .kqueue {
                    entry = slot.copy(slot.flags)
                }
            }
            swap(&entry, &room[index])
            _ = consume entry
        }
    }

    /// `execve`: closes what is closed on exec, and what stays is no longer closed on fork.
    public borrowing func execute(_ context: inout Sleepable) {
        var next = 0
        while let slot = takeNext(from: &next, .closeOnExec, &context) { Self.end(slot, &context) }
        slots.withLock(&context) { slots, _ in
            var from = 0
            while let index = slots.table.nextTaken(from: from) {
                slots.table.change(index) { slot in slot.flags = slot.flags & .closeOnExec }
                from = index + 1
            }
        }
    }

    // MARK: Flags, rights and limits

    /// `F_GETFD`, which needs no right. `EBADF`.
    public borrowing func flags(_ descriptor: Descriptor, _ context: inout Sleepable) throws(Errno) -> DescriptorFlags {
        try withSlot(descriptor, &context) { (slot) throws(Errno) in slot.flags }
    }

    /// `F_SETFD`.
    public borrowing func setFlags(
        _ descriptor: Descriptor, _ flags: DescriptorFlags, _ context: inout Sleepable
    ) throws(Errno) {
        try changeSlot(descriptor, &context) { (slot) throws(Errno) in
            slot.flags = flags | (slot.flags & .resolveBeneath)
        }
    }

    /// `cap_rights_get`
    public borrowing func rights(
        _ descriptor: Descriptor, _ context: inout Sleepable
    ) throws(Errno) -> CapabilityRights {
        try withSlot(descriptor, &context) { (slot) throws(Errno) in slot.rights }
    }

    /// `cap_rights_limit`: never more than it has, `ENOTCAPABLE`. Without `CAP_IOCTL` no ioctl
    /// is left, and without `CAP_FCNTL` no command.
    public borrowing func limitRights(
        _ descriptor: Descriptor, _ rights: CapabilityRights, _ context: inout Sleepable
    ) throws(Errno) {
        var old = IoctlLimit.all
        try changeSlot(descriptor, &context) { (slot) throws(Errno) in
            try slot.rights.limit(to: rights)
            if !rights.contains(.CAP_IOCTL) { old = exchange(&slot.ioctls, with: .none) }
            if !rights.contains(.CAP_FCNTL) { slot.fcntls = .none }
        }
        // A list is freed with no lock held.
        _ = consume old
    }

    /// `cap_ioctls_limit`: only codes that are allowed already. `EINVAL` for more than 256,
    /// `ENOTCAPABLE`, `ENOMEM`.
    public borrowing func limitIoctls(
        _ descriptor: Descriptor, _ codes: Span<UInt64>, _ context: inout Sleepable
    ) throws(Errno) {
        if codes.count > mostIoctls { throw .EINVAL }
        var new = IoctlLimit.none
        if codes.count != 0 {
            var table: Table<UInt64> = try Table(capacity: codes.count)
            for index in 0..<codes.count { try table.append(codes[index]) }
            guard let list = Ref(IoctlList(codes: table)) else { throw .ENOMEM }
            new = .list(list)
        }
        // What is not put in, and what was there, end after the lock.
        var holder: IoctlLimit = new
        try changeSlot(descriptor, &context) { (slot) throws(Errno) in
            switch holder {
            case .list(let list):
                for index in 0..<list.object.codes.count where !slot.ioctls.allows(list.object.codes[index]) {
                    throw .ENOTCAPABLE
                }
            case .all: break
            case .none: break
            }
            swap(&holder, &slot.ioctls)
        }
        _ = consume holder
    }

    /// `cap_ioctls_get`: fills `into` with as many as it takes, and returns how many there
    /// are. Nil: all are allowed.
    public borrowing func ioctls(
        _ descriptor: Descriptor, _ into: inout MutableSpan<UInt64>, _ context: inout Sleepable
    ) throws(Errno) -> Int? {
        try withSlot(descriptor, &context) { (slot) throws(Errno) -> Int? in
            switch slot.ioctls {
            case .all: return nil
            case .none: return 0
            case .list(let list):
                for index in 0..<min(into.count, list.object.codes.count) { into[index] = list.object.codes[index] }
                return list.object.codes.count
            }
        }
    }

    /// `cap_fcntls_limit`: `EINVAL` for bits that are none, `ENOTCAPABLE` for more than it has.
    public borrowing func limitFcntls(
        _ descriptor: Descriptor, _ commands: FcntlRights, _ context: inout Sleepable
    ) throws(Errno) {
        if !FcntlRights.all.contains(commands) { throw .EINVAL }
        try changeSlot(descriptor, &context) { (slot) throws(Errno) in
            if !slot.fcntls.contains(commands) { throw .ENOTCAPABLE }
            slot.fcntls = commands
        }
    }

    /// `cap_fcntls_get`
    public borrowing func fcntls(_ descriptor: Descriptor, _ context: inout Sleepable) throws(Errno) -> FcntlRights {
        try withSlot(descriptor, &context) { (slot) throws(Errno) in slot.fcntls }
    }

    // MARK: A slot under the lock

    private borrowing func withSlot<R: ~Copyable>(
        _ descriptor: Descriptor, _ context: inout Sleepable, _ body: (borrowing Slot) throws(Errno) -> R
    ) throws(Errno) -> R {
        var result: R? = nil
        var failure: Errno? = nil
        let found: Void? = lookUpSlot(slots, Int(descriptor.rawValue), &context) { (slot: borrowing Slot) in
            do throws(Errno) { result = try body(slot) } catch { failure = error }
        }
        guard case .some = found else { throw .EBADF }
        if let failure { throw failure }
        return result.take()!
    }

    private borrowing func changeSlot(
        _ descriptor: Descriptor, _ context: inout Sleepable, _ body: (inout Slot) throws(Errno) -> Void
    ) throws(Errno) {
        var failure: Errno? = nil
        let found: Bool = slots.withLock(&context) { slots, _ in
            let found: Void? = slots.table.change(Int(descriptor.rawValue)) { slot in
                do throws(Errno) { try body(&slot) } catch { failure = error }
            }
            guard case .some = found else { return false }
            return true
        }
        if !found { throw .EBADF }
        if let failure { throw failure }
    }
}

/// What a call brings to the layer: who is calling, and with what. The system calls make it,
/// and tests.
public struct FileCaller: ~Copyable {
    public var credential: Ref<Credential>
    public var limits: Ref<Limits>
    public var files: Use<DescriptorTable>
    public var directories: Use<Directories>

    public init(
        _ credential: consuming Ref<Credential>, _ limits: consuming Ref<Limits>, _ files: consuming Use<DescriptorTable>,
        _ directories: consuming Use<Directories>
    ) {
        self.credential = credential
        self.limits = limits
        self.files = files
        self.directories = directories
    }

    /// Ends the uses, with a thread that may sleep: the last one of a table closes its files.
    public consuming func end(_ context: inout Sleepable) {
        let files = files.share(), directories = directories.share()
        _ = consume self
        files.end(&context)
        directories.end(&context)
    }

    /// `RLIMIT_NOFILE`, as `enter` and `duplicate` take it.
    public var mostDescriptors: Int { Int(min(limits.object[.openFiles].current, UInt64(Int32.max))) }
}
