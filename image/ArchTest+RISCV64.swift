// SPDX-License-Identifier: BSD-2-Clause
#if arch(riscv64)
import Arch
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// Traps, interrupts, switches, page tables, a program and a second hart, at every boot.
// Its routines are in arch/riscv64/test.S. It leaves the kernel on tables of its own, in
// which the guards of CPU 0's two stacks are unmapped, so that an overflow faults.

/// What the trap handler is to take: 0 nothing, 1 the trap that is being provoked, 2 the
/// traps of the program.
private let expected = Atomic<UInt64>(0)
private let kind = Atomic<UInt64>(0)
private let kindValue = Atomic<UInt64>(0)
private let traps = Atomic<UInt64>(0)
/// Handlers that found interrupts on.
private let unmasked = Atomic<UInt64>(0)
/// Frames that did not hold what was in the registers.
private let badFrames = Atomic<UInt64>(0)
/// Traps whose handler found the interrupted code in its backtrace.
private let linked = Atomic<UInt64>(0)
private let softwareInterrupts = Atomic<UInt64>(0)
private let timerInterrupts = Atomic<UInt64>(0)
private let otherInterrupts = Atomic<UInt64>(0)
private let isHolding = Atomic<Bool>(false)
private let arrivedWhileHeld = Atomic<UInt64>(0)
private let returnsChecked = Atomic<UInt64>(0)
private let programStage = Atomic<UInt64>(0)
private let programFaults = Atomic<UInt64>(0)
private let switches = Atomic<UInt64>(0)
private let switchFaults = Atomic<UInt64>(0)

private enum Kind {
    static var breakpoint: UInt64 { 1 }
    static var illegal: UInt64 { 2 }
    static var alignment: UInt64 { 3 }
    static var read: UInt64 { 4 }
    static var write: UInt64 { 5 }
    static var execute: UInt64 { 6 }
    static var unknown: UInt64 { 7 }
}

private var pattern: UInt64 { 0x5a5a_0000_0000_0000 }
private var userPattern: UInt64 { 0x7500_0000_0000_0000 }
private var userAddress: UInt64 { 0x1000_0000 }
/// In no region that the boot table maps.
private var unmappedAddress: UInt64 { AddressMap.riscv64.direct.start + 0x1000 }
/// Beyond the RAM of QEMU's machine, and no device's.
private var holeAddress: UInt64 { 0x40_0000_0000 }
private var testVirtual: UInt64 { AddressMap.riscv64.dynamic.start + 0x20_0000 }
/// The timer's rate in QEMU's machine is 10 MHz.
private var second: UInt64 { 10_000_000 }

private func word(_ address: UInt64) -> UInt64 {
    // Sound: the test passes addresses of its own memory and of the boot's tables.
    unsafe UnsafePointer<UInt64>(bitPattern: UInt(address))!.pointee
}

private func setWord(_ address: UInt64, _ value: UInt64) {
    // Sound: as in `word`. Nothing else uses that memory.
    unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(address))!.pointee = value
}

/// The general register that a frame has in its n-th word.
private func register(ofFrameWord index: Int) -> Int {
    switch index {
    case 0...6: index + 1       // ra, sp, gp, tp, t0 to t2
    case 7...10: index + 21     // t3 to t6
    case 11, 12: index - 3      // s0, s1
    case 13...22: index + 5     // s2 to s11
    default: index - 13         // a0 to a7
    }
}

private func frameWord(_ frame: borrowing TrapFrame, _ index: Int) -> UInt64 {
    var copy = copy frame
    // Sound: the frame is 35 words, and the index is below that.
    return withUnsafeBytes(of: &copy) { bytes in unsafe bytes.load(fromByteOffset: index * 8, as: UInt64.self) }
}

private func setTimer(_ at: UInt64) {
    _ = riscv_sbi(0x54494D45, 0, UInt(at), 0, 0, 0)  // SBI's TIME extension
}

private func testInterrupt(_ source: InterruptSource, _ context: inout InInterrupt) {
    if !interrupts_masked() { unmasked.wrappingAdd(1, ordering: .relaxed) }
    if isHolding.load(ordering: .relaxed) { arrivedWhileHeld.wrappingAdd(1, ordering: .relaxed) }
    switch source.vector {
    case 1:
        riscv_clear_software_interrupt()
        softwareInterrupts.wrappingAdd(1, ordering: .relaxed)
    case 5:
        setTimer(.max)
        timerInterrupts.wrappingAdd(1, ordering: .relaxed)
    default:
        riscv_disable_each_interrupt()
        otherInterrupts.wrappingAdd(1, ordering: .relaxed)
    }
}

private func testBeforeReturn(_ frame: inout TrapFrame) {
    if !interrupts_masked() { unmasked.wrappingAdd(1, ordering: .relaxed) }
    returnsChecked.wrappingAdd(1, ordering: .relaxed)
}

private func testTrap(_ trap: Trap, _ frame: inout TrapFrame, _ context: inout InInterrupt) -> Disposition {
    if !interrupts_masked() { unmasked.wrappingAdd(1, ordering: .relaxed) }
    switch expected.load(ordering: .relaxed) {
    case 1: return provoked(trap, &frame)
    case 2: return fromProgram(trap, &frame)
    default: return .unhandled
    }
}

/// Records what arrived, and steps over the instruction.
private func provoked(_ trap: Trap, _ frame: inout TrapFrame) -> Disposition {
    var value: UInt64 = 0
    let found: UInt64
    switch trap {
    case .breakpoint: found = Kind.breakpoint
    case .illegalInstruction: found = Kind.illegal
    case .alignment(let address):
        found = Kind.alignment
        value = address ?? 0
    case .page(let fault):
        found = switch fault.wanted { case .read: Kind.read; case .write: Kind.write; case .execute: Kind.execute }
        value = fault.address
        if fault.isFromUser || fault.isPresent != nil { return .unhandled }
    case .unknown(let code, _):
        found = Kind.unknown
        value = code
    default: return .unhandled
    }
    // Once: a trap that is not the one provoked ends in a panic.
    expected.store(0, ordering: .relaxed)
    kind.store(found, ordering: .relaxed)
    kindValue.store(value, ordering: .relaxed)
    traps.wrappingAdd(1, ordering: .relaxed)

    // The frame has the patterns too. t0 has the case's own value, and a jump sets ra.
    for index in 0..<31 {
        let number = register(ofFrameWord: index)
        if number == 2 || number == 4 || number == 5 || (number == 1 && found == Kind.execute) { continue }
        if frameWord(frame, index) != pattern + UInt64(number) { badFrames.wrappingAdd(1, ordering: .relaxed) }
    }

    // The interrupted code must be in the handler's own backtrace.
    let here = processor_frame()
    let interrupted = frame.sepc
    // Sound: `stack_of` returns only memory that is a stack.
    unsafe Backtrace.walk(from: here, in: stack_of(here)) { address in
        if address == interrupted { linked.wrappingAdd(1, ordering: .relaxed) }
    }

    if found == Kind.execute {
        frame.sepc = frame.ra
    } else {
        // Sound: the instruction that trapped is in the kernel's code. Its two low bits say
        // how long it is.
        let first = unsafe UnsafePointer<UInt16>(bitPattern: UInt(frame.sepc))!.pointee
        frame.sepc += first & 3 == 3 ? 4 : 2
    }
    return .handled
}

/// The program of test.S: two system calls, a read of the kernel's memory, and one more.
private func fromProgram(_ trap: Trap, _ frame: inout TrapFrame) -> Disposition {
    let stage = programStage.load(ordering: .relaxed)
    let here = processor_frame()
    let stack = riscv_address_of_test_memory() + StackSlot.size
    // On the kernel's stack, with the area in tp again.
    var isRight = frame.sstatus & UInt64(RISCV_SSTATUS_SPP) == 0 && here > stack && here < stack + StackSlot.size - 16
        && riscv_read_tp() != userPattern + 4

    switch (stage, trap) {
    case (0, .systemCall), (1, .systemCall):
        // Every register, after entering the program and after returning to it.
        for index in 0..<31 {
            let number = register(ofFrameWord: index)
            if frameWord(frame, index) != (number == 2 ? 3 : userPattern + UInt64(number)) { isRight = false }
        }
        if frame.sepc != userAddress + stage * 4 { isRight = false }
        if stage == 1 { frame.t.0 = riscv_address_of_test_memory() }
        frame.sepc += 4
    case (2, .page(let fault)):
        if !fault.isFromUser || fault.wanted != .read || fault.address != riscv_address_of_test_memory() { isRight = false }
        frame.sepc += 4
    case (3, .systemCall):
        // Back to the kernel, on the stack that it left.
        frame.sepc = riscv_address_of_test_user_back()
        frame.sp = riscv_read_test_user_return()
        frame.sstatus = frame.sstatus & ~UInt64(RISCV_SSTATUS_SPIE) | UInt64(RISCV_SSTATUS_SPP)
    default:
        return .unhandled
    }
    if !isRight { programFaults.wrappingAdd(1, ordering: .relaxed) }
    programStage.store(stage + 1, ordering: .relaxed)
    return .handled
}

private func report(_ name: StaticString, _ passed: Bool) {
    log("  test \(name): \(passed ? "passed" : "FAILED")")
}

private func registersHold(_ results: InlineArray<32, UInt64>, _ target: UInt64, exceptRA: Bool) -> Bool {
    // The first word has sp from before, and the third sp from after.
    var isRight = results[0] == results[2]
    for number in 1..<32 where number != 2 && number != 4 && !(number == 1 && exceptRA) {
        if results[number] != (number == 5 ? target : pattern + UInt64(number)) {
            log("    x\(number) is \(hex: results[number])")
            isRight = false
        }
    }
    return isRight
}

private func runCase(_ which: UInt64, _ target: UInt64, _ results: inout InlineArray<32, UInt64>) {
    withUnsafeMutableBytes(of: &results) { bytes in
        // Sound: the routine writes 32 words.
        unsafe riscv_test_trap(which, target, bytes.baseAddress!.assumingMemoryBound(to: UInt64.self))
    }
}

/// Runs case `which` of riscv_test_trap. True when `wanted` arrived once, with `value`, and
/// every register and the stack pointer came back as they were.
private func provoke(_ which: UInt64, _ target: UInt64, _ wanted: UInt64, _ value: UInt64) -> Bool {
    var results = InlineArray<32, UInt64>(repeating: 0)
    let before = traps.load(ordering: .relaxed)
    let foundBefore = linked.load(ordering: .relaxed)
    kind.store(0, ordering: .relaxed)
    expected.store(1, ordering: .relaxed)
    runCase(which, target, &results)
    expected.store(0, ordering: .relaxed)

    var isRight = traps.load(ordering: .relaxed) == before + 1 && kind.load(ordering: .relaxed) == wanted
        && kindValue.load(ordering: .relaxed) == value && linked.load(ordering: .relaxed) == foundBefore + 1
    if !registersHold(results, target, exceptRA: wanted == Kind.execute) { isRight = false }
    if !isRight {
        log("    case \(which): kind \(kind.load(ordering: .relaxed)), value \(hex: kindValue.load(ordering: .relaxed))")
    }
    return isRight
}

private func testTraps() -> Bool {
    let odd = riscv_address_of_test_memory() + 5 * StackSlot.size + 1
    // Every case runs, also after one has failed.
    var isRight = true
    if !provoke(1, 0, Kind.breakpoint, 0) { isRight = false }
    if !provoke(2, 0, Kind.breakpoint, 0) { isRight = false }  // two bytes long
    if !provoke(3, 0, Kind.illegal, 0) { isRight = false }
    if !provoke(4, 0, Kind.illegal, 0) { isRight = false }  // two bytes long
    if !provoke(5, 0, Kind.illegal, 0) { isRight = false }  // the FPU
    if !provoke(6, odd, Kind.alignment, odd) { isRight = false }
    if !provoke(7, odd, Kind.alignment, odd) { isRight = false }  // cause 6, a store
    if !provoke(8, unmappedAddress, Kind.read, unmappedAddress) { isRight = false }
    if !provoke(9, unmappedAddress, Kind.write, unmappedAddress) { isRight = false }
    if !provoke(10, unmappedAddress, Kind.execute, unmappedAddress) { isRight = false }
    if !provoke(11, 0, Kind.breakpoint, 0) { isRight = false }  // a misaligned sp
    // No interrupted code had interrupts on.
    return isRight && returnsChecked.load(ordering: .relaxed) == 0
}

private func testFixups() -> Bool {
    let before = traps.load(ordering: .relaxed)
    let known = riscv_address_of_test_memory() + 5 * StackSlot.size
    setWord(known, 0x1234)
    return riscv_test_fixup(known) == 0x1234 && riscv_test_fixup(unmappedAddress) == .max
        && traps.load(ordering: .relaxed) == before
}

/// The software interrupt, with every register known; then the timer against a lock that is
/// taken and released all the time.
private func testInterruptArrival(_ context: inout Sleepable) -> Bool {
    var results = InlineArray<32, UInt64>(repeating: 0)
    riscv_enable_interrupt(1)
    riscv_raise_software_interrupt()
    runCase(12, 0, &results)
    riscv_disable_each_interrupt()
    guard softwareInterrupts.load(ordering: .relaxed) == 1, registersHold(results, 0, exceptRA: false) else { return false }

    let lock = SpinLock(UInt64(0))
    let rounds: UInt64 = 50
    var armed: UInt64 = 0
    var stayedMasked = false
    setTimer(.max)
    riscv_enable_interrupt(5)
    interrupts_restore(2)
    let deadline = cpu_counter() + 2 * second
    while timerInterrupts.load(ordering: .relaxed) < rounds, cpu_counter() < deadline {
        // Due while the lock is held, so it arrives at the release.
        if timerInterrupts.load(ordering: .relaxed) == armed {
            armed += 1
            setTimer(cpu_counter() + 20)
        }
        lock.withLock(&context) { count, _ in
            isHolding.store(true, ordering: .relaxed)
            let start = cpu_counter()
            while cpu_counter() - start < 100 {}
            count &+= 1
            isHolding.store(false, ordering: .relaxed)
        }
        if interrupts_masked() { stayedMasked = true }
    }
    _ = interrupts_mask()
    riscv_disable_each_interrupt()
    setTimer(.max)
    return !stayedMasked && timerInterrupts.load(ordering: .relaxed) == rounds
        && arrivedWhileHeld.load(ordering: .relaxed) == 0 && otherInterrupts.load(ordering: .relaxed) == 0
        // Each of them interrupted code that had interrupts on.
        && returnsChecked.load(ordering: .relaxed) == rounds + 1
}

/// Where context_switch keeps each side's stack pointer: the top word of its stack.
private var mainSave: UInt64 { boot_stack_high() - 8 }
private var otherSave: UInt64 { riscv_address_of_test_memory() + StackSlot.size - 8 }

private func token(_ number: UInt) -> UnsafeMutableRawPointer? {
    // Sound: a mark that is only compared, never followed.
    unsafe UnsafeMutableRawPointer(bitPattern: number)
}

/// Switches from the stack whose word is `from` to the one whose word is `to`, and counts
/// what had changed, or was not handed over, when this one was switched back to.
private func switchStacks(from: UInt64, to: UInt64, leaving: UInt, expecting: UInt, base: UInt64) {
    // Sound: only compared.
    var returned = unsafe token(0)
    // Sound: `from` is the top word of the stack that runs, kept for this, and `to` has the
    // stack pointer of a stack that was left or prepared.
    let changed = unsafe riscv_test_switch(UnsafeMutablePointer<UInt64>(bitPattern: UInt(from))!, word(to),
                                           token(leaving), base, &returned)
    // Sound: only compared.
    let isHandedOver = unsafe returned == token(expecting)
    switchFaults.wrappingAdd(changed + (isHandedOver ? 0 : 1), ordering: .relaxed)
}

private func switchedTo(_ left: UnsafeMutableRawPointer?, _ argument: UInt64) {
    // Sound: only compared.
    let isHandedOver = unsafe left == token(0xa0)
    if !isHandedOver || argument != 77 { switchFaults.wrappingAdd(1, ordering: .relaxed) }
    while true {
        switchStacks(from: otherSave, to: mainSave, leaving: 0xb0, expecting: 0xa0, base: 0x2222_0000)
        switches.wrappingAdd(1, ordering: .relaxed)
    }
}

private func testSwitch() -> Bool {
    // Sound: the slot is the test's, and `switchedTo` never returns.
    let prepared = unsafe thread_prepare(riscv_address_of_test_memory() + StackSlot.size, switchedTo, 77)
    setWord(otherSave, prepared)
    for _ in 0..<1000 {
        switchStacks(from: mainSave, to: otherSave, leaving: 0xa0, expecting: 0xb0, base: 0x1111_0000)
    }
    // The other side has come back from 999 switches: its last one is still away.
    return switchFaults.load(ordering: .relaxed) == 0 && switches.load(ordering: .relaxed) == 999
}

/// The test's tables, made from a copy of the boot's.
private struct Tables {
    let layout = currentPageTableLayout(hasSvpbmt: true)  // QEMU's "max" has it
    let bootRoot: UInt64
    /// From a physical address of the image to its linked one.
    let offset: UInt64
    private var used: UInt64 = 0

    init() {
        bootRoot = (cpu_read_satp() & (1 << 44 - 1)) << 12
        offset = riscv_address_of_boot_tables() &- bootRoot
    }

    func physical(_ linked: UInt64) -> Address<Physical> { Address(linked &- offset) }

    /// A page of zeros: the loader zeroed the test's memory, and each page is given once.
    mutating func newPage() -> UInt64 {
        used += 1
        return riscv_address_of_test_memory() + 5 * StackSlot.size + 4096 * used
    }

    func entry(_ table: UInt64, _ address: UInt64, _ level: Int) -> UInt64 {
        table + 8 * UInt64(layout.index(of: address, at: level))
    }

    /// The table below the entry, made when there is none.
    mutating func below(_ entry: UInt64) -> UInt64 {
        if case .table(let at) = layout.decode(PageTableEntry(bits: word(entry)), level: 1) { return at.rawValue &+ offset }
        let page = newPage()
        setWord(entry, layout.table(physical(page)).bits)
        return page
    }

    mutating func map(_ root: UInt64, _ address: UInt64, _ at: Address<Physical>, _ access: Access,
                      _ type: MemoryType = .normal) -> Bool {
        let middle = below(entry(root, address, 2))
        let last = below(entry(middle, address, 1))
        do throws(Errno) {
            setWord(entry(last, address, 0), try layout.leaf(at, level: 0, access, type).bits)
        } catch {
            return false
        }
        return true
    }

    /// Splits the 2 MiB piece of the image that holds the guard, with the rights that the
    /// boot table gave, and leaves the guard's pages out.
    mutating func unmapGuard(_ middle: UInt64, below stack: UInt64) {
        let guardStart = stack - StackSlot.stackSize
        let slot = entry(middle, guardStart, 1)
        let piece = word(slot)
        if piece & 0xe != 0 {  // a leaf
            let page = newPage()
            for index in 0..<512 as Range<UInt64> { setWord(page + 8 * index, piece + index << 10) }
            setWord(slot, layout.table(physical(page)).bits)
        }
        let last = below(slot)
        for index in 0..<4 as Range<UInt64> { setWord(entry(last, guardStart + 4096 * index, 0), 0) }
    }
}

private func makeTables(_ tables: inout Tables) -> (root: UInt64, isRight: Bool) {
    let root = tables.newPage()
    let kernel = tables.newPage()
    let boot = riscv_address_of_boot_tables()
    // The kernel's piece of the boot tables is their third page.
    for index in 0..<512 as Range<UInt64> {
        setWord(root + 8 * index, word(boot + 8 * index))
        setWord(kernel + 8 * index, word(boot + 0x2000 + 8 * index))
    }
    setWord(tables.entry(root, AddressMap.riscv64.image.start, 2), tables.layout.table(tables.physical(kernel)).bits)
    tables.unmapGuard(kernel, below: boot_stack_low())
    tables.unmapGuard(kernel, below: riscv_emergency_stack_low())

    let data = tables.physical(tables.newPage())
    var isRight = tables.map(root, testVirtual, data, Access(.read))
    if !tables.map(root, testVirtual + 0x1000, data, Access(.readWrite)) { isRight = false }
    if !tables.map(root, testVirtual + 0x2000, data, Access(.readWrite), .writeCombining) { isRight = false }
    if !tables.map(root, testVirtual + 0x3000, Address(holeAddress), Access(.readWrite), .device) { isRight = false }
    if !tables.map(root, testVirtual + 0x4000, data, Access(.readWrite), .device) { isRight = false }
    let program = tables.physical(riscv_address_of_test_program())
    if !tables.map(root, userAddress, program, Access(.readExecute, isUser: true, isGlobal: false)) { isRight = false }
    return (root, isRight)
}

/// Changes to the new tables for good, and lets the MMU say what their entries mean. It
/// gives one page two memory types, which real hardware does not keep coherent: enough to
/// see in QEMU that the MMU takes the bits.
private func testTables(_ tables: inout Tables, _ root: UInt64) -> Bool {
    let satp = cpu_read_satp()
    let rootPhysical = tables.physical(root).rawValue
    let wanted = UInt64(RISCV_SATP_SV39) | rootPhysical >> 12
    table_switch(rootPhysical)
    guard cpu_read_satp() == wanted else { return false }
    table_switch(tables.bootRoot)
    guard cpu_read_satp() == satp else { return false }
    table_switch(rootPhysical)

    let range = PageRange(start: Address(testVirtual), pages: 5)
    publish(range)
    // Each alias of the one page sees what another wrote.
    setWord(testVirtual + 0x1000, 0xfeed)
    var isRight = word(testVirtual) == 0xfeed && word(testVirtual + 0x2000) == 0xfeed && word(testVirtual + 0x4000) == 0xfeed
    if !provoke(9, testVirtual, Kind.write, testVirtual) { isRight = false }
    if !provoke(10, testVirtual + 0x1000, Kind.execute, testVirtual + 0x1000) { isRight = false }
    if !provoke(8, testVirtual + 0x3000, Kind.unknown, 5) { isRight = false }  // a load access fault

    // A mapping that loses a right: the second alias takes the first one's entry.
    let middle = tables.below(tables.entry(root, testVirtual, 2))
    let last = tables.below(tables.entry(middle, testVirtual, 1))
    setWord(tables.entry(last, testVirtual + 0x1000, 0), word(tables.entry(last, testVirtual, 0)))
    invalidateHere(range)
    if !provoke(9, testVirtual + 0x1000, Kind.write, testVirtual + 0x1000) { isRight = false }
    invalidateHere(PageRange(start: Address(testVirtual), pages: 1000))
    invalidateHere()
    return isRight && word(testVirtual + 0x1000) == 0xfeed
}

private func testProgram() -> Bool {
    let top = riscv_address_of_test_memory() + 2 * StackSlot.size
    let checked = returnsChecked.load(ordering: .relaxed)
    var isRight = true
    withInterruptsMasked { masked in
        // Sound: a mark that is only compared, never followed.
        unsafe setCurrentThread(token(0x7ead)!, stackTop: Address(top), &masked)
        // Sound: only compared.
        if unsafe currentThread() != token(0x7ead) { isRight = false }
        expected.store(2, ordering: .relaxed)
        // A program's stack pointer may be anything: a trap from it does not use it.
        riscv_test_enter_user(userAddress, 3)
        expected.store(0, ordering: .relaxed)
        // There is no thread yet, as before.
        percpu_set_thread(nil, boot_stack_high() - 16)
    }
    // Programs run with interrupts on: all but the first trap came from such code.
    return isRight && programStage.load(ordering: .relaxed) == 4 && programFaults.load(ordering: .relaxed) == 0
        && returnsChecked.load(ordering: .relaxed) == checked + 3
}

/// SBI's state of a hart: 0 started, 1 stopped. Nil when there is no such hart.
private func state(of hart: UInt64) -> Int? {
    let result = riscv_sbi(0x48534D, 2, UInt(hart), 0, 0, 0)
    return result.error == 0 ? Int(result.value) : nil
}

private func wait(ticks: UInt64, until done: () -> Bool) -> Bool {
    let start = cpu_counter()
    while !done() {
        if cpu_counter() - start > ticks { return false }
    }
    return true
}

/// The area of a CPU that is to start: what assembly reads of `struct percpu`.
private func fillArea(_ area: UInt64, id: UInt64, hart: UInt64, emergencyTop: UInt64) {
    setWord(area + UInt64(PERCPU_SELF), area)
    setWord(area + UInt64(PERCPU_ID), id | hart << 32)  // and the hardware id beside it
    setWord(area + UInt64(PERCPU_EMERGENCY_STACK_TOP), emergencyTop)
}

private func prepare(_ hart: UInt64, stackTop: UInt64, area: UInt64) {
    // Sound: the stack and the area are the test's, and stay.
    unsafe prepareStart(of: HardwareId(hart), stackTop: Address(stackTop),
                        area: UnsafeMutablePointer<percpu>(bitPattern: UInt(area))!)
}

private func isUntouched(_ from: UInt64, _ to: UInt64) -> Bool {
    for address in stride(from: from, to: to, by: 8) where word(address) != pattern { return false }
    return true
}

private func testStart(_ tables: inout Tables, _ root: UInt64, bootHart: HardwareId?) -> Bool {
    guard let bootHart, state(of: bootHart.rawValue) == 0 else {
        log("    the loader did not say which hart booted")
        return false
    }
    var first: UInt64?
    var late: UInt64?
    for hart in 0..<16 as Range<UInt64> where hart != bootHart.rawValue && state(of: hart) == 1 {
        if first == nil { first = hart } else if late == nil { late = hart }
    }
    guard let first, let late else {
        log("    fewer than two harts are stopped")
        return false
    }

    // The start table: the kernel's half of the test's table, and the start page one to one.
    let startRoot = tables.newPage()
    for index in 256..<512 as Range<UInt64> { setWord(startRoot + 8 * index, word(root + 8 * index)) }
    let page = tables.physical(startPageAddress.rawValue)
    guard tables.map(startRoot, page.rawValue, page, Access(.readExecute, isGlobal: false)) else { return false }
    // Sound: the table is as `setStartTable` asks, and the image can still be written.
    unsafe setStartTable(root: tables.physical(startRoot), startPage: page)

    let memory = riscv_address_of_test_memory()
    let stackTop = memory + 3 * StackSlot.size
    let area = tables.newPage()
    fillArea(area, id: 1, hart: first, emergencyTop: memory + 4 * StackSlot.size)
    // Sound: nothing names CPU 1 yet.
    unsafe setHardwareId(of: 1, to: HardwareId(first))
    prepare(first, stackTop: stackTop, area: area)
    do throws(Errno) {
        try startCpu(HardwareId(first))
    } catch {
        log("    startCpu failed: \(error.rawValue)")
        return false
    }
    if !wait(ticks: second, until: { arrivedCpus() == 1 }), giveUpStart(of: HardwareId(first)) {
        log("    hart \(first) did not arrive")
        return false
    }
    guard wait(ticks: second, until: { arrivedCpus() == 1 }) else { return false }
    let arrival = lastArrival()
    var isRight = arrival.area == area && arrival.threadPointer == area
        && arrival.frame > stackTop - StackSlot.stackSize && arrival.frame <= stackTop - 16
        && word(area + UInt64(PERCPU_KERNEL_STACK_TOP)) == stackTop - 16
        && state(of: first) == 0 && !giveUpStart(of: HardwareId(first))
    log("  hart \(first) started, beside the boot hart \(bootHart.rawValue)")

    // A hart that comes after CPU 0 has given up: it finds NONE, halts, and writes nothing.
    let lateTop = memory + 5 * StackSlot.size
    let lateArea = tables.newPage()
    prepare(late, stackTop: lateTop, area: lateArea)
    // After the preparing, which writes to the area: the hart is to find all of this as it is.
    for address in stride(from: lateTop - StackSlot.stackSize, to: lateTop, by: 8) { setWord(address, pattern) }
    for address in stride(from: lateArea, to: lateArea + 4096, by: 8) { setWord(address, pattern) }
    // And once more: it stays given up.
    guard giveUpStart(of: HardwareId(late)), giveUpStart(of: HardwareId(late)) else { return false }
    do throws(Errno) { try startCpu(HardwareId(late)) } catch { return false }
    guard wait(ticks: second, until: { state(of: late) == 0 }) else { return false }
    _ = wait(ticks: second / 10, until: { false })
    if arrivedCpus() != 1 || riscv_start_expected() != 0xffff_ffff_ffff_ffff { isRight = false }
    if !isUntouched(lateTop - StackSlot.stackSize, lateTop) || !isUntouched(lateArea, lateArea + 4096) { isRight = false }

    // The other hart is told to forget. A failure of SBI's call is a panic.
    var others = CpuSet()
    others.insert(1)
    invalidateOthers(PageRange(start: Address(testVirtual), pages: 2), others)
    invalidateOthers(PageRange(start: Address(testVirtual), pages: 1000), others)
    return isRight
}

/// What only this port can test, at every boot.
func testArch(_ loader: borrowing LoaderMetadata) {
    do throws(Errno) {
        try trapHandlers.start(TrapHandlers(interrupt: testInterrupt, trap: testTrap, nonMaskable: { _ in },
                                            beforeReturn: testBeforeReturn))
    } catch {
        return report("trap handlers", false)
    }
    // Sound: the boot code holds no lock here.
    var context = unsafe Sleepable()
    report("traps", testTraps())
    report("fixups", testFixups())
    report("interrupts arrive", testInterruptArrival(&context))
    report("switch", testSwitch())
    var tables = Tables()
    let made = makeTables(&tables)
    report("page tables", made.isRight && testTables(&tables, made.root))
    report("program", testProgram())
    report("second hart", testStart(&tables, made.root, bootHart: loader.bootHart()))
    report("handlers run masked", unmasked.load(ordering: .relaxed) == 0)
    report("frames hold the registers", badFrames.load(ordering: .relaxed) == 0)
}
#endif
