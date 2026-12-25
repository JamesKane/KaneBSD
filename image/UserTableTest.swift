// SPDX-License-Identifier: BSD-2-Clause
import Arch
import ArchC
import CFoundation
import Core
import KernelFoundation

// A program's page tables, built by hand and loaded on this CPU (docs/lld/address-spaces.md,
// The page tables). What an entry allows is asked of the CPU. No program runs, so what only
// a program may do, execute on arm64 and riscv64, is not asked. QEMU has no caches, so
// that `syncInstructionCache` does its work cannot be seen.

/// Two pages of a program's half, in one table of level 0.
private var userPage: UInt64 { 0x12_3456_6000 }
private var secondPage: UInt64 { userPage + 4096 }

/// Two `ud2`s and two more: where amd64 runs a page, it traps at once.
private var code: UInt64 { 0x0b0f_0b0f_0b0f_0b0f }

private func load(_ address: UInt64) -> UInt64 {
    // Sound: the test passes addresses that it has mapped.
    unsafe UnsafePointer<UInt64>(bitPattern: UInt(address))!.pointee
}

private func store(_ address: UInt64, _ value: UInt64) {
    // Sound: the test passes addresses that it has mapped to frames of its own.
    unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))!.pointee = value
}

private func rootRegister() -> UInt64 {
    #if arch(x86_64)
    cpu_read_cr3()
    #elseif arch(arm64)
    cpu_read_ttbr0_el1()
    #else
    cpu_read_satp()
    #endif
}

/// The kernel may reach a program's pages until `closeUserAccess`.
func openUserAccess() -> UInt64 {
    #if arch(x86_64)
    amd64_open_user_access()
    #elseif arch(arm64)
    arm64_open_user_access()
    #else
    riscv_open_user_access()
    return 0
    #endif
}

func closeUserAccess(_ opened: UInt64) {
    #if arch(x86_64)
    amd64_close_user_access(opened)
    #elseif arch(arm64)
    arm64_close_user_access(opened)
    #else
    riscv_close_user_access()
    #endif
}

/// Whether the kernel's fetch from a program's page that a program may run traps. Only
/// amd64 can run it, until CR4.SMEP is set.
private func kernelFetchTraps(_ isExecutable: Bool) -> Bool {
    #if arch(x86_64)
    !isExecutable || cpu_read_cr4() & 1 << 20 != 0
    #else
    true
    #endif
}

/// The frames of the test, each a page of one mapping, which is how they are written.
private struct Frames {
    let base: UInt64
    func address(_ number: Int) -> UInt64 { base + UInt64(number) * 4096 }
    func physical(_ number: Int) -> Address<Physical> {
        guard let found = KernelSpace.walker.lookUp(address(number), in: KernelTables()) else {
            panic("a page of a mapping is not mapped")
        }
        return found.physical
    }
}

/// Two roots, of up to four tables each, and two frames of a program's memory.
private enum Frame {
    static var root: Int { 0 }
    static var otherRoot: Int { 4 }
    static var first: Int { 8 }
    static var second: Int { 9 }
    static var count: Int { 10 }
}

/// A root with a copy of the kernel's slots, and tables down to the level 0 table of
/// `userPage`. Returns that table's slot of the page.
private func build(_ frames: Frames, root: Int) -> (TableSlot, TableSlot) {
    let layout = KernelSpace.walker.layout
    let tables = KernelTables()
    for number in root...(root + layout.topLevel) {
        for index in 0..<512 { store(frames.address(number) + 8 * UInt64(index), 0) }
    }
    var table = frames.physical(root)
    for index in layout.kernelRootSlots {
        tables.slot(table, index).set(tables.slot(KernelSpace.walker.root, index).entry)
    }
    var number = root
    for level in stride(from: layout.topLevel, to: 0, by: -1) {
        number += 1
        let below = frames.physical(number)
        tables.slot(table, layout.index(of: userPage, at: level)).set(layout.table(below))
        table = below
    }
    return (tables.slot(table, layout.index(of: userPage, at: 0)), tables.slot(table, layout.index(of: secondPage, at: 0)))
}

/// An error cannot happen: the frame is one of the test's, and the memory normal.
private func userLeaf(_ at: Address<Physical>, _ protection: Protection) -> PageTableEntry {
    do throws(Errno) {
        return try KernelSpace.walker.layout.userLeaf(at, protection, .normal)
    } catch {
        panic("no entry for a user page: error \(error.rawValue)")
    }
}

/// Whether the CPU allows of `userPage` what `protection` says, which maps `frame`.
private func allows(_ protection: Protection, _ frames: Frames, frame: Int) -> Bool {
    var right = true
    let word = userPage + 8
    let marker = load(frames.address(frame) + 8)
    #if arch(arm64)
    // As a program would: PAR_EL1.F says that it would fault.
    let physical = frames.physical(frame).rawValue
    let read = arm64_translate_user(userPage, false), write = arm64_translate_user(userPage, true)
    if (read & 1 == 0) != (protection != .none) { right = false }
    if (write & 1 == 0) != protection.contains(.write) { right = false }
    if read & 1 == 0 && read & 0x0000_ffff_ffff_f000 != physical { right = false }
    #endif
    let opened = openUserAccess()
    if protection == .none {
        if !readFaults(word) || !traps(.write, word) || !traps(.execute, userPage) { right = false }
    } else {
        if readFaults(word) { right = false } else if load(word) != marker { right = false }
        if protection.contains(.write) {
            store(userPage + 16, marker &+ UInt64(protection.rawValue))
            if load(frames.address(frame) + 16) != marker &+ UInt64(protection.rawValue) { right = false }
        } else if !traps(.write, userPage + 16) {
            right = false
        }
        if traps(.execute, userPage) != kernelFetchTraps(protection.contains(.execute)) { right = false }
    }
    closeUserAccess(opened)
    return right
}

/// Whether the word of `userPage` is that of `frame`.
private func reads(_ frames: Frames, frame: Int) -> Bool {
    let opened = openUserAccess()
    let right = !readFaults(userPage + 8) && load(userPage + 8) == load(frames.address(frame) + 8)
    closeUserAccess(opened)
    return right
}

private func isGone() -> Bool {
    let opened = openUserAccess()
    let right = readFaults(userPage + 8)
    closeUserAccess(opened)
    return right
}

private struct Results {
    var protections = true
    var invalidation = true
    var roots = true
}

/// With interrupts masked: no other thread may run on these roots.
private func run(_ frames: Frames) -> Results {
    let layout = KernelSpace.walker.layout
    let kernelRoot = KernelSpace.walker.root
    let before = rootRegister()
    var results = Results()
    let (slot, next) = build(frames, root: Frame.root)
    let (otherSlot, _) = build(frames, root: Frame.otherRoot)
    let first = frames.physical(Frame.first), second = frames.physical(Frame.second)
    let page = Address<UserVirtual>(userPage)
    loadUserRoot(frames.physical(Frame.root))
    if rootRegister() == before { results.roots = false }

    // Every mix, from no entry. The CPU writes nothing into an entry that it uses.
    for raw: UInt8 in 0...7 {
        guard let protection = Protection(rawValue: raw) else { continue }
        slot.set(.none)
        invalidateHere(page: page)
        let entry = userLeaf(first, protection)
        slot.set(entry)
        invalidateHere(page: page)
        if !allows(protection, frames, frame: Frame.first) || slot.entry != entry { results.protections = false }
    }

    // Each change is made to an entry that the CPU has just used.
    func use(_ entry: PageTableEntry) {
        slot.set(entry)
        invalidateHere(page: page)
        let opened = openUserAccess()
        if !readFaults(userPage + 8) { _ = load(userPage + 8) }
        closeUserAccess(opened)
    }
    // Another frame.
    use(userLeaf(first, .read))
    slot.set(userLeaf(second, .read))
    invalidateHere(page: page)
    if !reads(frames, frame: Frame.second) { results.invalidation = false }
    // More rights: a fault of a CPU that remembers fewer ends the same way.
    slot.set(userLeaf(second, Protection.read.union(.write)))
    invalidateHere(page: page)
    if !allows(Protection.read.union(.write), frames, frame: Frame.second) { results.invalidation = false }
    // Write is taken away from an entry that was written through.
    slot.set(layout.withoutWrite(slot.entry))
    invalidateHere(page: page)
    if !allows(.read, frames, frame: Frame.second) { results.invalidation = false }
    // The entry goes and the number stays.
    use(userLeaf(first, .all))
    slot.set(layout.kept(first))
    invalidateHere(page: page)
    if !allows(.none, frames, frame: Frame.first) || layout.decodeUser(slot.entry) != .kept(first) {
        results.invalidation = false
    }
    // All of a program's at once, of two pages.
    next.set(userLeaf(first, .read))
    use(userLeaf(first, .read))
    let opened = openUserAccess()
    if readFaults(secondPage + 8) { results.invalidation = false }
    slot.set(userLeaf(second, .read))
    next.set(.none)
    invalidateUserHere()
    if !readFaults(secondPage + 8) { results.invalidation = false }
    closeUserAccess(opened)
    if !reads(frames, frame: Frame.second) { results.invalidation = false }

    // Another program's root, straight from this one: nothing of this one is left.
    use(userLeaf(first, .read))
    otherSlot.set(userLeaf(second, .read))
    loadUserRoot(frames.physical(Frame.otherRoot))
    if !reads(frames, frame: Frame.second) { results.roots = false }
    loadUserRoot(frames.physical(Frame.root))
    if !reads(frames, frame: Frame.first) { results.roots = false }
    // The kernel's: the program's page is gone, though its entry is not.
    loadKernelRoot(kernelRoot)
    if rootRegister() != before || !isGone() { results.roots = false }
    return results
}

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

private func test(_ context: inout Sleepable) throws(Errno) {
    // The first mapping of this size may add tables of the kernel's, which stay.
    try Mapping.memory(pages: Frame.count, &context).end(&context)
    let held = outstandingFrames()
    let mapping = try Mapping.memory(pages: Frame.count, &context)
    let frames = Frames(base: mapping.start.rawValue)
    for (number, marker) in [(Frame.first, 0x1111 as UInt64), (Frame.second, 0x2222)] as InlineArray<2, (Int, UInt64)> {
        for offset in stride(from: 0, to: 4096 as UInt64, by: 8) { store(frames.address(number) + offset, code) }
        store(frames.address(number) + 8, marker)
        syncInstructionCache(frames.physical(number))
    }
    let results = withInterruptsMasked { _ in run(frames) }
    mapping.end(&context)
    report("user entries allow what they say", results.protections)
    report("user entries are forgotten", results.invalidation)
    report("user roots", results.roots)
    report("user tables leave nothing", outstandingFrames() == held)
}

func testUserTables(_ context: inout Sleepable) {
    do throws(Errno) {
        try test(&context)
    } catch {
        log("  error \(error.rawValue)")
        report("user tables", false)
    }
}
