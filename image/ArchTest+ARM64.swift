// SPDX-License-Identifier: BSD-2-Clause
#if arch(arm64)
import Arch
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// What only this port can test, at every boot: its traps, its tables, its switch and the
// start of a CPU. The handlers stay in place afterwards, and take nothing they do not
// expect, so the panic tests see what a kernel without them would.

private enum Kind: UInt32 {
    case none, page, breakpoint, singleStep, illegalInstruction, alignment, machineCheck, systemCall, unknown, userTrip
}

private let expected = Atomic<UInt32>(0)
/// One bit for each kind that arrived, and how many traps in all.
private let kinds = Atomic<UInt32>(0)
private let traps = Atomic<UInt32>(0)
private let faultAddress = Atomic<UInt64>(0)
private let faultWanted = Atomic<UInt32>(0)
private let faultPresent = Atomic<UInt32>(0)
private let softwareInterrupts = Atomic<UInt32>(0)
private let strayInterrupts = Atomic<UInt32>(0)
private let returns = Atomic<UInt32>(0)
private let ranUnmasked = Atomic<UInt32>(0)
private let resumeAt = Atomic<UInt64>(0)
private let resumeState = Atomic<UInt64>(0)
private let userSteps = Atomic<UInt32>(0)

/// QEMU's `virt`: the distributor, and CPU 0's redistributor with its frame for SGIs.
private let distributor: UInt64 = 0x0800_0000
private let redistributor: UInt64 = 0x080a_0000
private let privateFrame: UInt64 = 0x080b_0000
/// An address of `virt`'s first GiB where nothing answers.
private let nothingThere: UInt64 = 0x0b00_0000

private let softwareInterrupt: UInt64 = 1
private let userAddress: UInt64 = 100 << 30
private let userStack: UInt64 = 0x7_0000
private let fakeThread: UInt = 0x1234_5670
private let magic: UInt64 = 0x5eed_5eed_1234_5678

private func pattern(_ index: Int) -> UInt64 { 0xa5c3_0000_0000_0000 | UInt64(index) &* 0x0001_0001_0101 }

private func check(_ passed: Bool, _ what: StaticString) -> Bool {
    if !passed { log("  FAILED: \(what)") }
    return passed
}

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

/// Waits up to `milliseconds` for `condition`.
private func wait(_ milliseconds: UInt64, _ condition: () -> Bool) -> Bool {
    let end = cpu_counter() &+ arm64_read_frequency() / 1000 &* milliseconds
    while !condition() {
        if cpu_counter() >= end { return false }
        processor_pause()
    }
    return true
}

// MARK: Handlers

private func noteMask() {
    if !interrupts_masked() { ranUnmasked.wrappingAdd(1, ordering: .relaxed) }
}

private func sendToSelf() -> UInt64 { softwareInterrupt << 24 | 1 << (arm64_read_mpidr() & 0xf) }

private func onInterrupt(_ source: InterruptSource, _ context: inout InInterrupt) {
    noteMask()
    let id = arm64_read_icc_iar1() & 0xff_ffff
    // 1023: nothing is pending after all.
    if id == 1023 { return }
    if id == softwareInterrupt && source.vector == 0 {
        softwareInterrupts.wrappingAdd(1, ordering: .relaxed)
    } else {
        strayInterrupts.wrappingAdd(1, ordering: .relaxed)
        // So that it does not come again: an SGI or PPI, or a line.
        let frame = id < 32 ? privateFrame : distributor
        arm64_write_register(frame + 0x180 + 4 * (id / 32), 1 << UInt32(id % 32))
    }
    arm64_write_icc_eoir1(id)
}

private func beforeReturn(_ frame: inout TrapFrame) {
    noteMask()
    returns.wrappingAdd(1, ordering: .relaxed)
    // The software interrupt that arrived at EL0.
    if frame.spsr & 0xf == 0 && isFromOurProgram(frame) { userSteps.wrappingAdd(1, ordering: .relaxed) }
}

/// The program's stack was saved, and SP_EL0 and TPIDR_EL1 are the kernel's again.
private func isFromOurProgram(_ frame: TrapFrame) -> Bool {
    frame.sp == userStack && arm64_read_sp_el0() == UInt64(fakeThread) && arm64_read_tpidr_el1() != 0
}

private func registersArePattern(_ frame: TrapFrame) -> Bool {
    // Sound: the tuple is 30 words.
    var right = withUnsafeBytes(of: frame.x) { bytes in
        var right = true
        // x0 and x3 are the test's, and the program adds to x1.
        for index in 2..<30 where index != 3 {
            // Sound: inside the 30 words.
            if unsafe bytes.load(fromByteOffset: 8 * index, as: UInt64.self) != pattern(index) { right = false }
        }
        return right
    }
    if frame.lr != pattern(30) { right = false }
    return right
}

private func onUserTrap(_ trap: Trap, _ frame: inout TrapFrame) -> Disposition {
    guard isFromOurProgram(frame), registersArePattern(frame), frame.x.1 == pattern(1) &+ 1 else { return .unhandled }
    switch trap {
    case .page(let fault):
        guard fault.isFromUser, fault.wanted == .read, fault.isPresent == true, fault.address == frame.x.3 else { return .unhandled }
        frame.elr += 4
    case .systemCall:
        // Back to the kernel, where it was.
        frame.x.1 = pattern(1)
        frame.elr = resumeAt.load(ordering: .relaxed)
        frame.spsr = resumeState.load(ordering: .relaxed)
    default:
        return .unhandled
    }
    userSteps.wrappingAdd(1, ordering: .relaxed)
    return .handled
}

private func onTrap(_ trap: Trap, _ frame: inout TrapFrame, _ context: inout InInterrupt) -> Disposition {
    noteMask()
    let want = Kind(rawValue: expected.load(ordering: .relaxed)) ?? .none
    if want == .none { return .unhandled }
    traps.wrappingAdd(1, ordering: .relaxed)
    if frame.spsr & 0xf == 0 { return want == .userTrip ? onUserTrap(trap, &frame) : .unhandled }
    let kind: Kind
    switch trap {
    case .page(let fault):
        kind = .page
        faultAddress.store(fault.address, ordering: .relaxed)
        faultWanted.store(fault.wanted == .read ? 1 : fault.wanted == .write ? 2 : 3, ordering: .relaxed)
        faultPresent.store(fault.isPresent == true && !fault.isFromUser ? 1 : 0, ordering: .relaxed)
        // A jump to what may not run goes on where x30 says.
        if fault.wanted == .execute { frame.elr = frame.lr } else { frame.elr += 4 }
    case .breakpoint:
        kind = .breakpoint
        frame.elr += 4
        // The number in the BRK says what more to do.
        switch frame.esr & 0xffff {
        // PSTATE.IL.
        case 2: frame.spsr |= 1 << 20
        case 3:
            // SS set and D open in the saved state, and KDE and SS in MDSCR.
            frame.spsr = frame.spsr & ~(1 << 9) | 1 << 21
            arm64_write_mdscr(1 << 13 | 1)
        default: break
        }
    case .singleStep:
        kind = .singleStep
        arm64_write_mdscr(0)
        frame.spsr = frame.spsr & ~(1 << 21) | 1 << 9
    case .unknown:
        // The exception class of an illegal execution state.
        guard frame.esr >> 26 & 0x3f == 0x0e else { return .unhandled }
        kind = .unknown
        frame.spsr &= ~(1 << 20)
    case .illegalInstruction:
        kind = .illegalInstruction
        frame.elr += 4
    case .alignment(let address):
        kind = .alignment
        faultAddress.store(address ?? 0, ordering: .relaxed)
        frame.elr += 4
    case .machineCheck:
        kind = .machineCheck
        frame.elr += 4
    case .systemCall:
        // ELR is past the SVC already.
        kind = .systemCall
        if want == .userTrip && frame.esr & 0xffff == 1 {
            resumeAt.store(frame.elr, ordering: .relaxed)
            resumeState.store(frame.spsr, ordering: .relaxed)
            frame.elr = userAddress
            // EL0, with IRQs on and the rest masked. The interrupt is taken on the way.
            frame.spsr = 0x340
            frame.sp = userStack
            arm64_write_icc_sgi1r(sendToSelf())
        }
    default:
        return .unhandled
    }
    kinds.bitwiseOr(1 << kind.rawValue, ordering: .relaxed)
    return .handled
}

// MARK: Tables

/// Tables made in pages of the image, which are reached at their linked addresses.
private struct Tables {
    let layout = currentPageTableLayout()
    /// What a linked address of the image is above its physical one.
    let offset: UInt64
    private var used: UInt64 = 0

    init?() {
        let symbol = startPage()
        guard let physical = physicalAddress(ofKernel: symbol) else { return nil }
        offset = symbol &- physical
    }

    func physical(_ address: UInt64) -> Address<Physical> { Address(address &- offset) }

    mutating func page() -> UInt64 {
        precondition(used < 24)
        defer { used += 1 }
        return arm64_test_page(used)
    }

    func entry(_ table: UInt64, _ index: Int) -> UInt64 { load(table + UInt64(index) * 8) }

    func set(_ table: UInt64, _ index: Int, _ bits: UInt64) { store(table + UInt64(index) * 8, bits) }

    mutating func copy(_ table: UInt64) -> UInt64 {
        let new = page()
        for index in 0..<512 { set(new, index, entry(table, index)) }
        return new
    }

    /// The table that entry `index` of `table` points at.
    func below(_ table: UInt64, _ index: Int, level: Int) -> UInt64? {
        guard case .table(let at) = layout.decode(PageTableEntry(bits: entry(table, index)), level: level) else { return nil }
        return at.rawValue &+ offset
    }

    /// The table of 4 KiB pages for `address`, making what is missing on the way.
    mutating func pages(_ root: UInt64, _ address: UInt64) -> UInt64 {
        var table = root
        for level in stride(from: 3, to: 0, by: -1) {
            let index = layout.index(of: address, at: level)
            if let next = below(table, index, level: level) {
                table = next
                continue
            }
            let new = page()
            let block = entry(table, index)
            // A block of the boot table becomes 512 pages with its rights: writable and
            // executable, which the layout cannot say. Bit 1 makes a page of it.
            if block != 0 {
                for part in 0..<512 { set(new, part, block &+ UInt64(part) * 4096 | 2) }
            }
            set(table, index, layout.table(physical(new)).bits)
            table = new
        }
        return table
    }

    mutating func map(_ root: UInt64, _ address: UInt64, _ to: Address<Physical>, _ access: Access) -> Bool {
        let table = pages(root, address)
        do throws(Errno) {
            set(table, layout.index(of: address, at: 0), try layout.leaf(to, level: 0, access, .normal).bits)
            return true
        } catch {
            return false
        }
    }
}

/// Where the copy of the boot table has what it alone has.
private var testPages: UInt64 { AddressMap.kernel.image.start + 0x3000_0000 }

private func load(_ address: UInt64) -> UInt64 {
    // Sound: the callers pass addresses that are mapped: the test's pages and stacks, and
    // the tables of the boot and of the test.
    unsafe UnsafePointer<UInt64>(bitPattern: UInt(address))!.pointee
}

private func store(_ address: UInt64, _ value: UInt64) {
    // Sound: the callers pass memory of the test's pages and stacks, which no table in use
    // loses a mapping by.
    unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))!.pointee = value
}

/// Makes a copy of the boot table with the boot stacks' guards unmapped and three test
/// pages, goes to it, back, and on to it for good. Returns its root.
private func testTables(_ tables: inout Tables) -> (passed: Bool, root: UInt64) {
    let bootRoot = arm64_read_ttbr1() & 0x0000_ffff_ffff_f000
    let userHalf = cpu_read_ttbr0_el1()
    let boot = bootRoot &+ tables.offset
    guard let bootDirectory = tables.below(boot, 0, level: 3), let bootSecond = tables.below(bootDirectory, 0, level: 2) else {
        return (check(false, "the boot table is not as expected"), boot)
    }
    let root = tables.copy(boot)
    let directory = tables.copy(bootDirectory)
    let second = tables.copy(bootSecond)
    tables.set(root, 0, tables.layout.table(tables.physical(directory)).bits)
    tables.set(directory, 0, tables.layout.table(tables.physical(second)).bits)
    for guardIndex: UInt64 in 0..<3 {
        for page: UInt64 in 0..<4 {
            let address = arm64_boot_guard(guardIndex) + page * 4096
            let table = tables.pages(root, address)
            tables.set(table, tables.layout.index(of: address, at: 0), 0)
        }
    }
    let data = tables.page()
    store(data, magic)
    var passed = check(tables.map(root, testPages, tables.physical(data), Access(.readWrite))
        && tables.map(root, testPages + 4096, tables.physical(data), Access(.read)), "leaves for the test pages")
    let new = tables.physical(root).rawValue

    // table_switch leaves the user half empty, and the console is reached through it.
    table_switch(new)
    arm64_write_ttbr0(userHalf)
    passed = check(load(testPages) == magic, "the copy is in use") && passed
    table_switch(bootRoot)
    arm64_write_ttbr0(userHalf)
    passed = check(arm64_fixup_probe(testPages) == 1, "the boot table is back") && passed
    table_switch(new)
    arm64_write_ttbr0(userHalf)
    passed = check(load(testPages + 4096) == magic, "the copy is in use again") && passed
    passed = check(arm64_fixup_probe(arm64_boot_guard(0)) == 1, "the boot stack's guard is unmapped") && passed
    passed = testInvalidation(&tables, root, Address(tables.physical(data).rawValue)) && passed
    return (passed, root)
}

/// A page that is mapped, read and unmapped, once for each way of forgetting it.
private func testInvalidation(_ tables: inout Tables, _ root: UInt64, _ data: Address<Physical>) -> Bool {
    let address = testPages + 2 * 4096
    let range = PageRange(start: Address(address), pages: 1)
    let table = tables.pages(root, address)
    let index = tables.layout.index(of: address, at: 0)
    var passed = true
    for way in 0..<3 {
        if !tables.map(root, address, data, Access(.read)) { passed = false }
        publish(range)
        // Read, so that the TLB has it.
        if arm64_fixup_probe(address) != 0 { passed = false }
        tables.set(table, index, 0)
        switch way {
        case 0: invalidateHere(range)
        case 1: invalidateOthers(range, CpuSet())
        default: invalidateHere()
        }
        if arm64_fixup_probe(address) != 1 { passed = false }
    }
    return check(passed, "a page is gone once it is invalidated")
}

// MARK: Traps

/// Runs a probe with `x0` and `x3`. True when every register, sp and the
/// flags came through it.
private func registersSurvive(_ x0: UInt64, x3: UInt64 = pattern(3), _ probe: arm64_probe) -> Bool {
    var before = InlineArray<32, UInt64>(repeating: 0)
    var after = InlineArray<34, UInt64>(repeating: 0)
    for index in 0..<31 { before[index] = pattern(index) }
    before[0] = x0
    before[3] = x3
    // N and C.
    before[31] = 0xa000_0000
    withUnsafeMutableBytes(of: &before) { input in
        withUnsafeMutableBytes(of: &after) { output in
            // Sound: the routine reads 32 words of the first and writes 34 of the second.
            unsafe arm64_run_probe(probe, input.baseAddress!.assumingMemoryBound(to: UInt64.self),
                       output.baseAddress!.assumingMemoryBound(to: UInt64.self))
        }
    }
    var passed = after[31] == after[32] && after[33] == before[31]
    for index in 0..<31 where after[index] != before[index] { passed = false }
    return passed
}

/// One trap or two, of exactly these kinds, and every register as it was.
private func provoke(_ name: StaticString, _ want: Kind, then: Kind = .none, x0: UInt64 = pattern(0),
                     x3: UInt64 = pattern(3), _ probe: arm64_probe) -> Bool {
    let before = traps.load(ordering: .relaxed)
    kinds.store(0, ordering: .relaxed)
    expected.store(want.rawValue, ordering: .relaxed)
    let survived = registersSurvive(x0, x3: x3, probe)
    expected.store(0, ordering: .relaxed)
    var mask: UInt32 = 1 << want.rawValue
    if then != .none { mask |= 1 << then.rawValue }
    var count: UInt32 = then == .none ? 1 : 2
    // The trip to a program: a system call into it, its fault, and one out of it.
    if want == .userTrip { (mask, count) = (1 << Kind.systemCall.rawValue, 3) }
    let arrived = kinds.load(ordering: .relaxed) == mask && traps.load(ordering: .relaxed) &- before == count
    return check(survived && arrived, name)
}

private func pageFault(at address: UInt64, wanted: UInt32, present: Bool) -> Bool {
    faultAddress.load(ordering: .relaxed) == address && faultWanted.load(ordering: .relaxed) == wanted
        && faultPresent.load(ordering: .relaxed) == (present ? 1 : 0)
}

private func testTraps() -> Bool {
    var passed = provoke("breakpoint", .breakpoint, PROBE_BREAKPOINT)
    passed = provoke("illegal instruction", .illegalInstruction, PROBE_UNDEFINED) && passed
    passed = provoke("system call", .systemCall, PROBE_SYSTEM_CALL) && passed
    let absent = testPages + 3 * 4096
    passed = provoke("reading nothing", .page, x0: absent, PROBE_READ) && passed
    passed = check(pageFault(at: absent, wanted: 1, present: false), "what the read fault says") && passed
    passed = provoke("writing read-only", .page, x0: testPages + 4096, PROBE_WRITE) && passed
    passed = check(pageFault(at: testPages + 4096, wanted: 2, present: true), "what the write fault says") && passed
    passed = provoke("running data", .page, x0: testPages, PROBE_EXECUTE) && passed
    passed = check(pageFault(at: testPages, wanted: 3, present: true), "what the execute fault says") && passed
    passed = provoke("misaligned exclusive", .alignment, x0: testPages + 1, PROBE_EXCLUSIVE) && passed
    passed = check(faultAddress.load(ordering: .relaxed) == testPages + 1, "where it was misaligned") && passed
    passed = provoke("external abort", .machineCheck, x0: nothingThere, PROBE_READ) && passed
    passed = provoke("illegal state", .breakpoint, then: .unknown, PROBE_ILLEGAL_STATE) && passed
    passed = provoke("single step", .breakpoint, then: .singleStep, PROBE_STEP) && passed
    return passed
}

private func testFixups() -> Bool {
    let before = traps.load(ordering: .relaxed)
    // A fault here would be a panic if it reached the handlers, which expect nothing.
    return check(arm64_fixup_probe(testPages) == 0 && arm64_fixup_probe(testPages + 3 * 4096) == 1
        && traps.load(ordering: .relaxed) == before, ".fixups")
}

// MARK: Interrupts

/// What the GIC was, so that it can be left as it was found.
private struct Gic {
    let control: UInt32
    let waker: UInt32
    let group: UInt32
    let priority: UInt32
    let enabled: UInt32
    let system: UInt64
    let mask: UInt64
    let groupEnable: UInt64

    /// Only what delivers the software interrupt to CPU 0.
    init?() {
        control = arm64_read_register(distributor)
        // ARE, and then group 1.
        arm64_write_register(distributor, control | 1 << 4)
        arm64_write_register(distributor, control | 1 << 4 | 1 << 1)
        waker = arm64_read_register(redistributor + 0x14)
        // ProcessorSleep off, and ChildrenAsleep follows.
        arm64_write_register(redistributor + 0x14, waker & ~(1 << 1))
        guard wait(100, { arm64_read_register(redistributor + 0x14) & 1 << 2 == 0 }) else { return nil }
        group = arm64_read_register(privateFrame + 0x80)
        priority = arm64_read_register(privateFrame + 0x400)
        enabled = arm64_read_register(privateFrame + 0x100)
        // Every private interrupt that firmware left on goes off, but ours.
        arm64_write_register(privateFrame + 0x180, ~0)
        arm64_write_register(privateFrame + 0x80, group | 1 << UInt32(softwareInterrupt))
        arm64_write_register(privateFrame + 0x400, priority & ~0xff00 | 0x8000)
        arm64_write_register(privateFrame + 0x100, 1 << UInt32(softwareInterrupt))
        system = arm64_read_icc_sre()
        arm64_write_icc_sre(system | 1)
        mask = arm64_read_icc_pmr()
        groupEnable = arm64_read_icc_igrpen1()
        arm64_write_icc_pmr(0xff)
        arm64_write_icc_igrpen1(1)
    }

    func restore() {
        arm64_write_icc_igrpen1(groupEnable)
        arm64_write_icc_pmr(mask)
        arm64_write_icc_sre(system)
        arm64_write_register(privateFrame + 0x180, ~0)
        arm64_write_register(privateFrame + 0x80, group)
        arm64_write_register(privateFrame + 0x400, priority)
        arm64_write_register(privateFrame + 0x100, enabled)
        arm64_write_register(redistributor + 0x14, waker)
        arm64_write_register(distributor, control)
    }
}

private func testInterrupt() -> Bool {
    let before = softwareInterrupts.load(ordering: .relaxed)
    let back = returns.load(ordering: .relaxed)
    var passed = check(registersSurvive(sendToSelf(), PROBE_INTERRUPT), "registers across an interrupt")
    passed = check(softwareInterrupts.load(ordering: .relaxed) == before + 1, "the software interrupt arrives") && passed
    passed = check(returns.load(ordering: .relaxed) == back + 1, "beforeReturn after an interrupt") && passed
    return passed
}

/// An interrupt that is raised inside a lock arrives when the lock's release turns
/// interrupts on again.
private func testInterruptAroundLock() -> Bool {
    let lock = SpinLock<UInt32>(0)
    // Sound: the boot code, which holds no lock.
    var context = unsafe Sleepable()
    let start = softwareInterrupts.load(ordering: .relaxed)
    var passed = true
    arm64_interrupts_on()
    for round: UInt32 in 1...200 {
        let inside = lock.withLock(&context) { value, _ in
            value += 1
            arm64_write_icc_sgi1r(sendToSelf())
            for _ in 0..<100 { processor_pause() }
            return softwareInterrupts.load(ordering: .relaxed)
        }
        if inside != start + round - 1 { passed = false }
        if !wait(100, { softwareInterrupts.load(ordering: .relaxed) == start + round }) {
            passed = false
            break
        }
        if interrupts_masked() { passed = false }
    }
    arm64_interrupts_off()
    return check(passed, "an interrupt in a loop of a spin lock")
}

// MARK: A program

/// There are no programs yet. One page of instructions at EL0, in a user half of its own,
/// shows that a trap from there saves the program's stack and finds the kernel's registers.
private func testProgram(_ tables: inout Tables) -> Bool {
    let userHalf = cpu_read_ttbr0_el1()
    let bootRoot = (userHalf & 0x0000_ffff_ffff_f000) &+ tables.offset
    guard let bootDirectory = tables.below(bootRoot, 0, level: 3),
          let physical = physicalAddress(ofKernel: arm64_user_page_address()) else { return check(false, "a user half") }
    let root = tables.copy(bootRoot)
    let directory = tables.copy(bootDirectory)
    tables.set(root, 0, tables.layout.table(tables.physical(directory)).bits)
    guard tables.map(root, userAddress, Address(physical), Access(.readExecute, isUser: true, isGlobal: false)) else {
        return check(false, "a user leaf")
    }
    arm64_write_ttbr0(tables.physical(root).rawValue)
    let stackTop = boot_stack_high() - 16
    // Sound: the address is only compared, and interrupts are masked here.
    unsafe percpu_set_thread(UnsafeMutableRawPointer(bitPattern: fakeThread), stackTop)
    let interrupts = softwareInterrupts.load(ordering: .relaxed)
    userSteps.store(0, ordering: .relaxed)
    var passed = provoke("a trip to EL0 and back", .userTrip, x3: testPages, PROBE_USER_TRIP)
    // Returns to EL0 after the interrupt and after the fault, and the fault and the system
    // call themselves.
    passed = check(userSteps.load(ordering: .relaxed) == 4 && softwareInterrupts.load(ordering: .relaxed) == interrupts + 1,
                   "what arrived from EL0") && passed
    passed = check(arm64_read_sp_el0() == UInt64(fakeThread), "the thread after EL0") && passed
    percpu_set_thread(nil, stackTop)
    arm64_write_ttbr0(userHalf)
    return passed
}

// MARK: Switching

private let otherRounds = Atomic<UInt32>(0)
private let otherFaults = Atomic<UInt32>(0)

/// Each thread's sp is kept in the top word of its stack.
private func saveWord(_ stack: UInt64) -> UInt64 { arm64_test_stack_top(stack) - 8 }

private func switchTo(_ next: UInt64, saving save: UInt64, as previous: UInt, seed: UInt64) -> (wrong: UInt64, left: UInt64) {
    var left: UInt64 = 0
    // Sound: `save` is a free word of a test stack, `next` is a stack that was left, and the
    // previous thread is a number that is only compared.
    let wrong = unsafe arm64_switch_probe(UnsafeMutablePointer(bitPattern: UInt(save))!, next,
                                          UnsafeMutableRawPointer(bitPattern: previous), seed, &left)
    return (wrong, left)
}

private func otherThread(_ left: UInt64, _ argument: UInt64) {
    var from = left
    while true {
        if from != 0x1000 || argument != 0x77 { otherFaults.wrappingAdd(1, ordering: .relaxed) }
        otherRounds.wrappingAdd(1, ordering: .relaxed)
        let back = switchTo(load(saveWord(4)), saving: saveWord(3), as: 0x2000, seed: 0x2222_0000)
        otherFaults.wrappingAdd(UInt32(truncatingIfNeeded: back.wrong), ordering: .relaxed)
        from = back.left
    }
}

private func testSwitch() -> Bool {
    // Sound: only the address of `left` is read, and `otherThread` never returns.
    var next = unsafe thread_prepare(arm64_test_stack_top(3), { left, argument in
        // Sound: as above.
        otherThread(UInt64(UInt(bitPattern: left)), argument)
    }, 0x77)
    var passed = true
    withInterruptsMasked { _ in
        for round: UInt32 in 1...1000 {
            let back = switchTo(next, saving: saveWord(4), as: 0x1000, seed: 0x1111_0000)
            if back.wrong != 0 || back.left != 0x2000 || otherRounds.load(ordering: .relaxed) != round { passed = false }
            next = load(saveWord(3))
        }
    }
    return check(passed && otherFaults.load(ordering: .relaxed) == 0, "two threads switch with their registers")
}

// MARK: Another CPU

/// The area of a CPU that is to start, in a page of the pool.
private func makeArea(_ tables: inout Tables, id: UInt32, stack: UInt64) -> UInt64 {
    let area = tables.page()
    store(area + UInt64(PERCPU_SELF), area)
    // The id, and the hardware id's low half beside it.
    store(area + UInt64(PERCPU_ID), UInt64(id) | UInt64(id) << 32)
    store(area + UInt64(PERCPU_EMERGENCY_STACK_TOP), arm64_test_stack_top(stack + 1))
    return area
}

private func offer(_ id: HardwareId, area: UInt64, stack: UInt64) {
    // Sound: the area and the stacks are this test's, for this CPU alone.
    unsafe prepareStart(of: id, stackTop: Address(arm64_test_stack_top(stack)),
                           area: UnsafeMutablePointer(bitPattern: UInt(area))!)
}

private func start(_ id: HardwareId) -> Bool {
    do throws(Errno) {
        try startCpu(id)
        return true
    } catch {
        log("  startCpu: error \(error.rawValue)")
        return false
    }
}

private func testSecondCpu(_ tables: inout Tables, kernelRoot: UInt64) {
    // QEMU's `virt` takes PSCI by HVC at EL1, and by SMC at EL2.
    usePsci(cpu_read_currentel() >> 2 == 2 ? .smc : .hvc)
    let userRoot = tables.page()
    let physical = tables.physical(startPage())
    guard tables.map(userRoot, physical.rawValue, physical, Access(.readExecute, isGlobal: false)) else {
        return report("second CPU", false)
    }
    setStartRoots(userHalf: tables.physical(userRoot), kernelHalf: tables.physical(kernelRoot))

    let first = HardwareId(1)
    let firstArea = makeArea(&tables, id: 1, stack: 0)
    offer(first, area: firstArea, stack: 0)
    var passed = check(start(first), "PSCI starts a CPU")
    passed = check(wait(1000, { arrivedCpus() == 1 }), "it arrives") && passed
    let arrival = lastArrival()
    let top = arm64_test_stack_top(0)
    passed = check(arrival.id == 1, "with its own area") && passed
    passed = check(arrival.stackAddress < top && arrival.stackAddress >= top - StackSlot.stackSize, "on its own stack") && passed
    passed = check(load(firstArea + UInt64(PERCPU_KERNEL_STACK_TOP)) == top - 16, "its area has its stack's top") && passed
    passed = check(!giveUpStart(of: first) && startBlockExpects() == UInt64(START_ARRIVED),
                   "it claimed the block") && passed
    report("second CPU", passed)

    // Given up before it comes: it must halt, and leave the stack and the area alone.
    let second = HardwareId(2)
    let area = makeArea(&tables, id: 2, stack: 2)
    let stackTop = arm64_test_stack_top(2)
    for address in stride(from: stackTop - StackSlot.stackSize, to: stackTop, by: 8) { store(address, magic) }
    offer(second, area: area, stack: 2)
    passed = check(giveUpStart(of: second), "CPU 0 takes the block back")
    passed = check(start(second), "PSCI starts it all the same") && passed
    _ = wait(100, { false })
    passed = check(isPoweredOn(second), "it is on") && passed
    passed = check(arrivedCpus() == 1 && startBlockExpects() == UInt64(START_NONE), "it did not arrive") && passed
    var untouched = load(area + UInt64(PERCPU_THREAD)) == 0 && load(area + UInt64(PERCPU_KERNEL_STACK_TOP)) == 0 && load(area + UInt64(PERCPU_ON_EMERGENCY_STACK)) == 0
    for address in stride(from: stackTop - StackSlot.stackSize, to: stackTop, by: 8) where load(address) != magic {
        untouched = false
    }
    passed = check(untouched, "it touched nothing") && passed
    report("refused CPU", passed)
}

// MARK: All of it

func testArch(_ loader: borrowing LoaderMetadata) {
    do throws(Errno) {
        try trapHandlers.start(TrapHandlers(interrupt: { onInterrupt($0, &$1) }, trap: { onTrap($0, &$1, &$2) },
                                            nonMaskable: { _ in }, beforeReturn: { beforeReturn(&$0) }))
    } catch {
        return report("trap handlers", false)
    }
    report("MAIR", ARM64PageTable.deviceIndex == UInt64(MAIR_DEVICE) && ARM64PageTable.normalIndex == UInt64(MAIR_NORMAL)
        && ARM64PageTable.nonCachedIndex == UInt64(MAIR_NONCACHED))
    guard var tables = Tables() else { return report("tables", false) }
    let copy = testTables(&tables)
    report("tables", copy.passed)
    report("traps", testTraps())
    report("fixups", testFixups())
    if let gic = Gic() {
        report("interrupt", testInterrupt())
        report("interrupt and lock", testInterruptAroundLock())
        report("program", testProgram(&tables))
        gic.restore()
    } else {
        report("interrupt", false)
    }
    report("switch", testSwitch())
    testSecondCpu(&tables, kernelRoot: copy.root)
    report("handlers masked", ranUnmasked.load(ordering: .relaxed) == 0 && strayInterrupts.load(ordering: .relaxed) == 0)
}
#endif
