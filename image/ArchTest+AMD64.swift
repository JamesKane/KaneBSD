// SPDX-License-Identifier: BSD-2-Clause
#if arch(x86_64)
import Arch
import ArchC
import CFoundation
import KernelFoundation
import Synchronization

// What only this port can test, at every boot: probe.S knows the registers, and the pages
// that the test maps and starts CPUs with are in .bss, in amd64_test_memory.

// The pages of that memory.
private enum Page {
    static var switchStack: Int { 0 }  // 4 pages
    static var userTrapStack: Int { 4 }  // 4
    static var firstStack: Int { 8 }  // 4
    static var secondStack: Int { 12 }  // 4
    static var firstArea: Int { 16 }
    static var secondArea: Int { 17 }
    static var firstEmergency: Int { 18 }  // 4
    static var secondEmergency: Int { 22 }  // 4
    static var tableCopy: Int { 26 }
    static var startTables: Int { 27 }  // 3
    static var splitTables: Int { 30 }  // 4
    static var data: Int { 34 }
    static var code: Int { 35 }
    static var userCode: Int { 36 }
    static var userStack: Int { 37 }
}

private func page(_ number: Int) -> UInt64 { amd64_test_memory_address() + 4096 * UInt64(number) }

/// Only for addresses of the test's own memory, of the loader's tables and lists, and of
/// pages that nothing else uses: all are mapped where the test reads them.
private func read(_ address: UInt64) -> UInt64 {
    // Sound: see above.
    unsafe UnsafeRawPointer(bitPattern: UInt(address))!.loadUnaligned(as: UInt64.self)
}

private func write(_ address: UInt64, _ value: UInt64) {
    // Sound: see above, and it can be written.
    unsafe UnsafeMutableRawPointer(bitPattern: UInt(address))!.storeBytes(of: value, as: UInt64.self)
}

private func report(_ name: StaticString, _ passed: Bool) { log("  test \(name): \(passed ? "passed" : "FAILED")") }

private func bootArea() -> UInt64 {
    // Sound: only the address is taken.
    UInt64(UInt(bitPattern: unsafe amd64_boot_area_start()))
}

private func gsBase() -> UInt64 { amd64_rdmsr(UInt32(AMD64_MSR_GS_BASE)) }

// MARK: Page tables

private var addressBits: UInt64 { 0x000f_ffff_ffff_f000 }

/// The address of the entry for `address` at `level`, in the tables in use. Those are in the
/// first 4 GiB, which is mapped one to one.
private func entry(for address: UInt64, at level: Int) -> UInt64 {
    let layout = currentPageTableLayout()
    var table = cpu_read_cr3() & addressBits
    var at = layout.topLevel
    while true {
        let place = table + 8 * UInt64(layout.index(of: address, at: at))
        if at == level { return place }
        table = read(place) & addressBits
        at -= 1
    }
}

private func physical(_ address: UInt64) -> UInt64 {
    let layout = currentPageTableLayout()
    var level = layout.topLevel
    while true {
        if case .leaf(let at, _, _) = layout.decode(PageTableEntry(bits: read(entry(for: address, at: level))), level: level) {
            return at.rawValue + address & (layout.span(at: level) - 1)
        }
        level -= 1
    }
}

private let splitTablesUsed = Atomic<Int>(0)

/// Makes the 2 MiB around `address` 512 pages of 4 KiB, with the same rights, so that one
/// of them can be changed.
private func split(_ address: UInt64) {
    let middle = entry(for: address, at: 1)
    let large = read(middle)
    guard large & 0x80 != 0 else { return }
    let table = page(Page.splitTables + splitTablesUsed.wrappingAdd(1, ordering: .relaxed).oldValue)
    let tablePhysical = physical(table)
    let first = large & addressBits & ~0x1f_ffff
    for index: UInt64 in 0..<512 {
        write(table + 8 * index, (first + index * 4096) | (large & 0x7f) | (large & 0x100))
    }
    write(middle, currentPageTableLayout().table(Address(tablePhysical)).bits)
    invalidateHere()
}

/// Maps the 4 KiB page at `address` anew, as `access` says. Nil unmaps it.
private func remap(_ address: UInt64, _ access: Access?) {
    split(address)
    let place = entry(for: address, at: 0)
    let at = read(place) & addressBits
    var bits: UInt64 = 0
    if let access {
        do throws(Errno) {
            bits = try currentPageTableLayout().leaf(Address(at), level: 0, access, .normal).bits
        } catch {
            return report("remap", false)
        }
    } else {
        // Kept, so that the address of the frame stays known.
        bits = at
    }
    write(place, bits)
    publish(PageRange(start: Address(address), pages: 1))
    invalidateHere(PageRange(start: Address(address), pages: 1))
}

// MARK: The handlers

private enum Mode: UInt32, AtomicRepresentable {
    case off, probe, user, iretq
}

private let mode = Atomic<Mode>(.off)
private let taken = Atomic<UInt64>(0)
private let takenValue = Atomic<UInt64>(0)
private let count = Atomic<Int>(0)
private let faults = Atomic<Int>(0)
private let returns = Atomic<Int>(0)
private let unexpected = Atomic<Int>(0)
private let vectorSeen = Atomic<UInt32>(0)
private let step = Atomic<Int>(0)
private let iretqInKernel = Atomic<Bool>(false)

/// A trap as two words.
private func describe(_ trap: Trap) -> (UInt64, UInt64) {
    switch trap {
    case .page(let fault):
        let wanted: UInt64 = switch fault.wanted { case .read: 0; case .write: 1; case .execute: 2 }
        return (1 | wanted << 8 | (fault.isFromUser ? 1 << 12 : 0) | (fault.isPresent == true ? 1 << 13 : 0), fault.address)
    case .breakpoint: return (2, 0)
    case .singleStep: return (3, 0)
    case .illegalInstruction: return (4, 0)
    case .arithmetic: return (5, 0)
    case .alignment: return (6, 0)
    case .machineCheck: return (7, 0)
    case .nonMaskable: return (8, 0)
    case .doubleFault: return (9, 0)
    case .stackOverflow: return (10, 0)
    case .systemCall: return (11, 0)
    case .interrupt(let source): return (12, UInt64(source.vector))
    case .unknown(let code, let value): return (13 | code << 8, value)
    }
}

private func check(_ condition: Bool) {
    if !condition { faults.wrappingAdd(1, ordering: .relaxed) }
}

/// What holds in every handler: interrupts are masked, and %gs is this CPU's.
private func checkHandlerState() {
    check(amd64_rflags() & 0x200 == 0)
    check(percpu_id() == 0)
}

private func registersMatch(_ frame: TrapFrame) -> Bool {
    frame.rdi == amd64_get_in(0) && frame.rsi == amd64_get_in(1) && frame.rdx == amd64_get_in(2)
        && frame.rcx == amd64_get_in(3) && frame.r8 == amd64_get_in(4) && frame.r9 == amd64_get_in(5)
        && frame.rax == amd64_get_in(6) && frame.rbx == amd64_get_in(7) && frame.rbp == amd64_get_in(8)
        && frame.r10 == amd64_get_in(9) && frame.r11 == amd64_get_in(10) && frame.r12 == amd64_get_in(11)
        && frame.r13 == amd64_get_in(12) && frame.r14 == amd64_get_in(13) && frame.r15 == amd64_get_in(14)
}

/// Whether a backtrace from here reaches the instruction that was interrupted.
private func backtraceReaches(_ address: UInt64) -> Bool {
    var found = false
    let here = processor_frame()
    // Sound: `stack_of` returns only memory that is a stack, so all of it can be read.
    unsafe Backtrace.walk(from: here, in: stack_of(here)) { if $0 == address { found = true } }
    return found
}

private func record(_ trap: Trap) {
    let words = describe(trap)
    taken.store(words.0, ordering: .relaxed)
    takenValue.store(words.1, ordering: .relaxed)
    count.wrappingAdd(1, ordering: .relaxed)
    amd64_set_seen(1)
}

private func onInterrupt(_ source: InterruptSource, _ context: inout InInterrupt) {
    checkHandlerState()
    if source.vector == 0x40 {
        vectorSeen.store(source.vector, ordering: .relaxed)
        record(.interrupt(source))
        amd64_apic_write(0xb0, 0)  // end of interrupt
    } else {
        unexpected.wrappingAdd(1, ordering: .relaxed)
        if source.vector != 0xff { amd64_apic_write(0xb0, 0) }
    }
}

private func onNonMaskable(_ frame: inout TrapFrame) {
    checkHandlerState()
    check(gsBase() == bootArea())
    record(.nonMaskable)
}

private func onBeforeReturn(_ frame: inout TrapFrame) {
    checkHandlerState()
    returns.wrappingAdd(1, ordering: .relaxed)
}

/// Sends the frame back to the kernel, where probe.S said.
private func resume(_ frame: inout TrapFrame) {
    frame.rip = amd64_get_resume_at()
    frame.rsp = amd64_get_stack_at()
    frame.cs = UInt64(AMD64_KERNEL_CS)
    frame.ss = UInt64(AMD64_KERNEL_SS)
    frame.rflags = 2
}

private func onTrap(_ trap: Trap, _ frame: inout TrapFrame, _ context: inout InInterrupt) -> Disposition {
    switch mode.load(ordering: .relaxed) {
    case .off:
        return .unhandled
    case .probe:
        checkHandlerState()
        check(registersMatch(frame))
        check(backtraceReaches(frame.rip))
        record(trap)
        switch trap {
        case .singleStep: frame.rflags &= ~0x100
        case .doubleFault, .stackOverflow:
            check(frame.rsp == amd64_get_bad_stack())
            frame.rsp = amd64_get_stack_at()
            frame.rip = amd64_get_resume_at()
        case .page, .illegalInstruction, .arithmetic, .unknown: frame.rip = amd64_get_resume_at()
        default: break  // the CPU left %rip after the instruction
        }
        return .handled
    case .user:
        checkHandlerState()
        check(frame.cs == UInt64(AMD64_USER_CS) && frame.ss == UInt64(AMD64_USER_SS))
        check(registersMatch(frame))
        // On the stack that the TSS names, also for the single step, whose vector has its own.
        let here = processor_frame()
        check(here > page(Page.userTrapStack) && here <= page(Page.userTrapStack + 4))
        check(gsBase() != 0 && amd64_rdmsr(UInt32(AMD64_MSR_KERNEL_GS_BASE)) == 0)
        record(trap)
        let words = describe(trap)
        switch step.wrappingAdd(1, ordering: .relaxed).oldValue {
        case 0: check(words.0 == 2)
        case 1:
            check(words.0 == 3)
            frame.rflags &= ~0x100
        case 2:
            // From a program: reading a page of the kernel's that is there.
            check(words.0 == 1 | 1 << 12 | 1 << 13 && words.1 == amd64_get_in(6))
            frame.rip += 3
        default:
            check(words.0 == 4)
            resume(&frame)
        }
        return .handled
    case .iretq:
        checkHandlerState()
        let words = describe(trap)
        // An address that is not canonical: iretq faults in the kernel, or in the program.
        check(words.0 == 13 | 13 << 8 && words.1 == 0)
        let back = amd64_user_code_address() & 0xfff + page(Page.userCode) + amd64_user_code_size() - 2
        if frame.cs & 3 == 0 {
            check(frame.rip == amd64_user_iretq_address())
            iretqInKernel.store(true, ordering: .relaxed)
            // The frame that iretq was about to take: repaired, it runs again.
            write(frame.rsp, back)
        } else {
            frame.rip = back
        }
        mode.store(.user, ordering: .relaxed)
        step.store(3, ordering: .relaxed)
        return .handled
    }
}

// MARK: Traps

private func setRegisters() {
    for number: UInt32 in 0..<15 { amd64_set_in(number, 0x0101_0101_0101_0101 &* UInt64(number + 1)) }
}

private func registersKept() -> Bool {
    for number: UInt32 in 0..<15 where amd64_get_in(number) != amd64_get_out(number) { return false }
    return true
}

/// Runs probe.S's `kind` with the registers as set, and checks that exactly one trap came,
/// which was `expected`, and that every register is as before.
private func probe(_ kind: UInt64, _ expected: (UInt64, UInt64), _ name: StaticString) {
    count.store(0, ordering: .relaxed)
    faults.store(0, ordering: .relaxed)
    mode.store(.probe, ordering: .relaxed)
    amd64_probe(kind)
    mode.store(.off, ordering: .relaxed)
    let passed = count.load(ordering: .relaxed) == 1 && faults.load(ordering: .relaxed) == 0
        && taken.load(ordering: .relaxed) == expected.0 && takenValue.load(ordering: .relaxed) == expected.1
        && registersKept() && amd64_on_emergency_stack() == 0
    report(name, passed)
    if !passed {
        log("    traps \(count.load(ordering: .relaxed)) faults \(faults.load(ordering: .relaxed)) code \(hex: taken.load(ordering: .relaxed)) value \(hex: takenValue.load(ordering: .relaxed))")
    }
}

private let unmapped: UInt64 = 0x1_0000_0000  // the loader maps 4 GiB, and the image

private func testTraps() {
    remap(page(Page.data), Access(.read))
    remap(page(Page.code), Access(.readWrite))

    setRegisters()
    amd64_set_in(6, unmapped + 0x128)
    probe(0, (1, unmapped + 0x128), "page fault reading")
    setRegisters()
    amd64_set_in(6, unmapped + 0x130)
    probe(1, (1 | 1 << 8, unmapped + 0x130), "page fault writing")
    setRegisters()
    amd64_set_in(6, unmapped + 0x2000)
    probe(2, (1 | 2 << 8, unmapped + 0x2000), "page fault executing")
    setRegisters()
    amd64_set_in(6, page(Page.data) + 8)
    probe(1, (1 | 1 << 8 | 1 << 13, page(Page.data) + 8), "write to a read-only page")
    setRegisters()
    amd64_set_in(6, page(Page.code))
    probe(2, (1 | 2 << 8 | 1 << 13, page(Page.code)), "running data")

    setRegisters()
    probe(3, (2, 0), "breakpoint")
    setRegisters()
    probe(4, (3, 0), "single step")
    setRegisters()
    probe(5, (4, 0), "illegal instruction")
    setRegisters()
    amd64_set_in(3, 0)
    probe(6, (5, 0), "arithmetic")
    setRegisters()
    amd64_set_in(6, 0x8000_0000_0000_0000)
    probe(0, (13 | 13 << 8, 0), "unknown (general protection)")
    setRegisters()
    probe(7, (7, 0), "machine check")
    setRegisters()
    probe(8, (8, 0), "nmi vector")

    setRegisters()
    amd64_set_bad_stack(unmapped + 0x7000)
    probe(13, (9, 0), "double fault")
    setRegisters()
    // The stack's lowest address: bit 14 is set, and the next push is in the guard.
    amd64_set_bad_stack(boot_stack_low())
    probe(13, (10, 0), "stack overflow")

    // With %gs holding what a program could have put there, the four vectors with stacks
    // of their own still find their CPU, and put it back.
    let area = gsBase()
    let garbage: UInt64 = 0x1000
    var kept = true
    for (kind, expected): (UInt64, UInt64) in [(8, 8), (7, 7), (4, 3), (13, 9)] as InlineArray<4, (UInt64, UInt64)> {
        setRegisters()
        amd64_set_bad_stack(unmapped + 0x7000)
        amd64_wrmsr(UInt32(AMD64_MSR_GS_BASE), garbage)
        count.store(0, ordering: .relaxed)
        faults.store(0, ordering: .relaxed)
        mode.store(.probe, ordering: .relaxed)
        amd64_probe(kind)
        mode.store(.off, ordering: .relaxed)
        kept = kept && gsBase() == garbage
        amd64_wrmsr(UInt32(AMD64_MSR_GS_BASE), area)
        kept = kept && count.load(ordering: .relaxed) == 1 && faults.load(ordering: .relaxed) == 0
            && taken.load(ordering: .relaxed) == expected && registersKept()
    }
    report("traps with another %gs", kept)

    // beforeReturn: after a trap of code with interrupts on, and never from a stack of a
    // vector's own.
    let state = interrupts_mask()
    interrupts_restore(0x200)
    returns.store(0, ordering: .relaxed)
    setRegisters()
    probe(3, (2, 0), "breakpoint, interrupts on")
    let afterBreakpoint = returns.load(ordering: .relaxed)
    setRegisters()
    probe(4, (3, 0), "single step, interrupts on")
    setRegisters()
    probe(8, (8, 0), "nmi vector, interrupts on")
    _ = interrupts_mask()
    interrupts_restore(state)
    report("beforeReturn", afterBreakpoint == 1 && returns.load(ordering: .relaxed) == 1)
}

private func testFixups() {
    let good = amd64_probe_fetch(page(Page.data))
    let bad = amd64_probe_fetch(unmapped)
    report("fixups", good == read(page(Page.data)) && bad == ~0)
}

// MARK: Interrupts

private func testInterrupts(_ context: inout Sleepable) {
    let state = interrupts_mask()
    let masks = (amd64_inb(0x21), amd64_inb(0xa1))
    amd64_outb(0x21, 0xff)  // the 8259s, if the firmware left them open
    amd64_outb(0xa1, 0xff)
    let spurious = amd64_apic_read(0xf0)
    amd64_apic_write(0xf0, spurious | 0x1ff)  // on, spurious vector 0xff
    let me = amd64_apic_id()
    let isExtended = amd64_apic_mode() == 2
    let command: UInt32 = 0x4040  // fixed, vector 0x40, to one CPU

    /// Raises it with a known value in every register, and waits with interrupts on.
    func raise(_ kind: UInt64, _ low: UInt32, _ expected: (UInt64, UInt64), _ name: StaticString) {
        setRegisters()
        if isExtended {
            amd64_set_in(3, 0x830)
            amd64_set_in(6, UInt64(low))
            amd64_set_in(2, UInt64(me))
        } else {
            amd64_apic_write(0x310, me << 24)
            amd64_set_in(7, (amd64_rdmsr(UInt32(AMD64_MSR_APIC_BASE)) & addressBits) + 0x300)
            amd64_set_in(6, UInt64(low))
        }
        probe(isExtended ? kind : kind + 2, expected, name)
    }
    returns.store(0, ordering: .relaxed)
    raise(10, command, (12, 0x40), "interrupt")
    report("beforeReturn after an interrupt", returns.load(ordering: .relaxed) == 1)
    raise(9, 0x4400, (8, 0), "nmi")

    // The roadmap's test: the lock's release turns interrupts on again, and the one that
    // was raised inside arrives.
    let lock = SpinLock<Int>(0)
    var passed = true
    count.store(0, ordering: .relaxed)
    faults.store(0, ordering: .relaxed)
    interrupts_restore(0x200)
    for round in 0..<1000 {
        lock.withLock(&context) { value, _ in
            value += 1
            passed = passed && amd64_apic_send(me, command)
            for _ in 0..<10 { processor_pause() }
            passed = passed && count.load(ordering: .relaxed) == round
        }
        var waited = 0
        while count.load(ordering: .relaxed) == round, waited < 10_000_000 {
            processor_pause()
            waited += 1
        }
        passed = passed && count.load(ordering: .relaxed) == round + 1 && amd64_rflags() & 0x200 != 0
    }
    _ = interrupts_mask()
    report("interrupts around a lock", passed && faults.load(ordering: .relaxed) == 0)

    amd64_apic_write(0xf0, spurious)
    amd64_outb(0x21, masks.0)
    amd64_outb(0xa1, masks.1)
    interrupts_restore(state)
    log("  local APIC mode \(isExtended ? "x2APIC" : "xAPIC"), unexpected interrupts \(unexpected.load(ordering: .relaxed))")
}

// MARK: Switching

private var firstToken: UInt64 { 0x1111 }
private var secondToken: UInt64 { 0x2222 }
private let secondFaults = Atomic<Int>(0)

private func saveWord(_ stack: Int) -> UInt64 { page(stack + 4) - 8 }
private var bootSaveWord: UInt64 { boot_stack_high() - 8 }

/// The other context. It is entered by the first switch, and only switches back.
private func secondContext(_ left: UnsafeMutableRawPointer?, _ argument: UInt64) {
    if UInt64(UInt(bitPattern: left)) != firstToken || argument != 0x5eed {
        secondFaults.wrappingAdd(1, ordering: .relaxed)
    }
    while true {
        let previous = amd64_switch_probe(saveWord(Page.switchStack), bootSaveWord, secondToken, 0xb000)
        if previous != firstToken { secondFaults.wrappingAdd(1, ordering: .relaxed) }
    }
}

private func testSwitch() {
    // Sound: the stack is the test's own, and `secondContext` does not return.
    let new = unsafe thread_prepare(page(Page.switchStack + 4), secondContext, 0x5eed)
    write(saveWord(Page.switchStack), new)
    var passed = true
    withInterruptsMasked { context in
        for _ in 0..<1000 {
            passed = passed && amd64_switch_probe(bootSaveWord, saveWord(Page.switchStack), firstToken, 0xa000) == secondToken
        }

        // The current thread, and the stack that a program's trap would take.
        let old = read(page(Page.userTrapStack))
        let port = gsBase() + UInt64(AMD64_AREA_TSS) + 4
        let stackBefore = read(port)
        // Sound: an address that is only stored and compared.
        let thread = unsafe UnsafeMutableRawPointer(bitPattern: UInt(page(Page.userTrapStack)))!
        // Sound: as above.
        unsafe setCurrentThread(thread, stackTop: Address(page(Page.userTrapStack + 4)), &context)
        // Sound: only compared.
        let current = unsafe currentThread()
        // Sound: the same.
        let isSet = unsafe current == thread
        passed = passed && isSet && read(port) == page(Page.userTrapStack + 4) - 16
            && cpuId(&context) == 0 && old == read(page(Page.userTrapStack))
        percpu_set_thread(nil, stackBefore)  // there was no thread before
    }
    report("switch", passed && secondFaults.load(ordering: .relaxed) == 0)
}

private func testTableSwitch() {
    let old = cpu_read_cr3()
    let root = old & addressBits
    let copy = page(Page.tableCopy)
    for index: UInt64 in 0..<512 { write(copy + 8 * index, read(root + 8 * index)) }
    let marker = read(page(Page.data))
    let copyPhysical = physical(copy)
    let state = interrupts_mask()
    table_switch(copyPhysical)
    let onCopy = cpu_read_cr3() == copyPhysical && read(page(Page.data)) == marker
    table_switch(old)
    interrupts_restore(state)
    report("table switch", onCopy && cpu_read_cr3() == old)
}

// MARK: User mode, as far as it goes without programs

private func testUserMode() {
    let code = page(Page.userCode), stack = page(Page.userStack)
    // The code is copied to the same offset in its page as it has in the image's.
    let from = amd64_user_code_address()
    let start = code + from & 0xfff
    for offset in stride(from: 0, to: amd64_user_code_size(), by: 8) {
        write(start + offset, read(from + offset))
    }
    remap(code, Access(.readExecute, isUser: true, isGlobal: false))
    remap(stack, Access(.readWrite, isUser: true, isGlobal: false))
    let top = entry(for: code, at: 3), third = entry(for: code, at: 2)
    let oldTop = read(top), oldThird = read(third)
    write(top, oldTop | 4)
    write(third, oldThird | 4)
    invalidateHere()

    let state = interrupts_mask()
    let port = gsBase() + UInt64(AMD64_AREA_TSS) + 4
    let oldStack = read(port)
    write(port, page(Page.userTrapStack + 4) - 16)
    let area = gsBase()

    setRegisters()
    amd64_set_in(6, boot_stack_high() - 8)
    step.store(0, ordering: .relaxed)
    count.store(0, ordering: .relaxed)
    faults.store(0, ordering: .relaxed)
    returns.store(0, ordering: .relaxed)
    mode.store(.user, ordering: .relaxed)
    amd64_enter_user(start, stack + 4096)
    report("traps from user mode", count.load(ordering: .relaxed) == 4 && faults.load(ordering: .relaxed) == 0
        && returns.load(ordering: .relaxed) == 4 && gsBase() == area
        && amd64_rdmsr(UInt32(AMD64_MSR_KERNEL_GS_BASE)) == 0)

    setRegisters()
    count.store(0, ordering: .relaxed)
    faults.store(0, ordering: .relaxed)
    mode.store(.iretq, ordering: .relaxed)
    amd64_enter_user(0x0000_8000_0000_0000, stack + 4096)
    mode.store(.off, ordering: .relaxed)
    report("iretq that faults", count.load(ordering: .relaxed) == 1 && faults.load(ordering: .relaxed) == 0 && gsBase() == area)
    log("  iretq to a bad address faults in \(iretqInKernel.load(ordering: .relaxed) ? "the kernel" : "user mode")")

    write(port, oldStack)
    write(top, oldTop)
    write(third, oldThird)
    invalidateHere()
    interrupts_restore(state)
}

// MARK: Starting CPUs

/// Two pages below 1 MiB that the memory map calls conventional, or 0. The map is in the
/// loader's metadata (sys/x86/include/metadata.h, struct efi_map_header).
private func lowPages() -> UInt64 {
    var record = amd64_boot_metadata_address()
    for _ in 0..<1000 {
        let type = read(record) & 0xffff_ffff, size = read(record) >> 32
        if type == 0 { break }
        // MODINFO_METADATA | MODINFOMD_EFI_MAP
        if type == 0x9004 {
            let map = record + 8
            let total = read(map), stride = read(map + 8)
            var descriptor = map + 32
            while descriptor < map + 32 + total {
                let kind = read(descriptor) & 0xffff_ffff
                let first = max(read(descriptor + 8), 0x1000)
                let end = min(read(descriptor + 8) + 4096 * read(descriptor + 24), 0x10_0000)
                if kind == 7, first + 0x2000 <= end { return first }  // EfiConventionalMemory
                descriptor += stride
            }
        }
        record += 8 + (size + 7) & ~7
    }
    return 0
}

private func prepare(_ id: UInt32, _ hardwareId: UInt32, area: Int, stack: Int, emergency: Int) {
    for offset: UInt64 in 0..<512 { write(page(area) + 8 * offset, 0) }
    // Sound: a page of the test's memory, for this CPU only, with stacks of its own.
    let cpu = unsafe amd64_area_init(UnsafeMutableRawPointer(bitPattern: UInt(page(area)))!, id, hardwareId,
                                     page(emergency + 1), page(emergency + 2), page(emergency + 3), page(emergency + 4))
    // Sound: as above.
    unsafe prepareStart(of: HardwareId(UInt64(hardwareId)), stackTop: Address(page(stack + 4)), area: cpu)
}

private func wait(cycles: UInt64) {
    let start = cpu_counter()
    while cpu_counter() &- start < cycles { processor_pause() }
}

private func testStart() {
    let low = lowPages()
    guard low != 0 else { return report("low pages", false) }
    // The start table: the kernel's half is that in use, and the user half maps only the
    // start page, one to one.
    let root = low + 0x1000, tables = Page.startTables
    let layout = currentPageTableLayout()
    for index: UInt64 in 0..<512 {
        write(low + 8 * index, 0)
        write(root + 8 * index, index < 256 ? 0 : read(cpu_read_cr3() & addressBits + 8 * index))
    }
    write(root, layout.table(Address(physical(page(tables)))).bits)
    write(page(tables), layout.table(Address(physical(page(tables + 1)))).bits)
    write(page(tables + 1) + 8 * (low >> 21), layout.table(Address(physical(page(tables + 2)))).bits)
    let oneToOne = page(tables + 2) + 8 * ((low >> 12) & 511)
    do throws(Errno) {
        let leaf = try layout.leaf(Address(low), level: 0, Access(.readExecute, isGlobal: false), .normal)
        write(oneToOne, leaf.bits & ~0x20)  // not accessed: the CPU that walks it says so
        // Sound: the page is conventional memory that nothing uses, mapped one to one.
        try unsafe installStartCode(on: Address(low), at: UnsafeMutableRawPointer(bitPattern: UInt(low))!, root: Address(root))
    } catch {
        return report("start page", false)
    }

    // The APIC ids of QEMU's machine. Another machine's come from its tables, later.
    prepare(1, 1, area: Page.firstArea, stack: Page.firstStack, emergency: Page.firstEmergency)
    let before = arrivedCpus()
    do throws(Errno) { try startCpu(HardwareId(1)) } catch { return report("start a CPU", false) }
    var waited = 0
    while arrivedCpus() == before, waited < 10000 {
        wait(cycles: 100_000)
        waited += 1
    }
    let arrival = lastArrival()
    let tss = page(Page.firstArea) + UInt64(AMD64_AREA_GDT) + 8 * 9
    report("start a CPU", arrivedCpus() == before + 1 && arrival.id == 1 && UInt64(arrival.area) == page(Page.firstArea)
        && arrival.stack > page(Page.firstStack) && arrival.stack < page(Page.firstStack + 4)
        && amd64_start_expected() == 0xffff_ffff_ffff_fffe && !giveUpStart(of: HardwareId(1))
        && (read(tss) >> 40) & 0xff == 0x8b)  // its TSS is loaded

    // One that comes after it was given up: it walks the start table, and touches nothing.
    let pattern: UInt64 = 0x5afe_5afe_5afe_5afe
    for offset: UInt64 in 0..<2048 { write(page(Page.secondStack) + 8 * offset, pattern) }
    prepare(2, 2, area: Page.secondArea, stack: Page.secondStack, emergency: Page.secondEmergency)
    let givenUp = giveUpStart(of: HardwareId(2))
    write(oneToOne, read(oneToOne) & ~0x20)
    do throws(Errno) { try startCpu(HardwareId(2)) } catch { return report("start a CPU too late", false) }
    wait(cycles: 500_000_000)
    var untouched = true
    for offset: UInt64 in 0..<2048 where read(page(Page.secondStack) + 8 * offset) != pattern { untouched = false }
    let secondTss = page(Page.secondArea) + UInt64(AMD64_AREA_GDT) + 8 * 9
    report("a CPU that comes too late halts", givenUp && untouched && arrivedCpus() == before + 1
        && read(oneToOne) & 0x20 != 0 && amd64_start_expected() == 0xffff_ffff_ffff_ffff
        && (read(secondTss) >> 40) & 0xff == 0x89  // never loaded
        && read(page(Page.secondArea) + UInt64(PERCPU_KERNEL_STACK_TOP)) == 0)
}

private func testEntry() {
    let efer = cpu_read_efer(), cr4 = cpu_read_cr4()
    var passed = efer & UInt64(AMD64_EFER_NXE) != 0 && cpu_read_cr0() & 1 << 16 != 0 && cr4 & 0xa0 == 0xa0
    passed = passed && amd64_rdmsr(UInt32(AMD64_MSR_PAT)) == 0x0007_0106_0007_0106
    passed = passed && gsBase() == bootArea() && read(gsBase()) == gsBase()
    // Sound: only compared.
    let thread = unsafe currentThread()
    // Sound: the same.
    passed = passed && (unsafe thread == nil) && cpuHint() == 0
    passed = passed && read(gsBase() + UInt64(AMD64_AREA_TSS) + 4) == boot_stack_high() - 16
    report("entry", passed)
}

func testArch(_ loader: borrowing LoaderMetadata) {
    // Sound: this is the boot thread, which holds no lock here.
    var context = unsafe Sleepable()
    testEntry()
    do throws(Errno) {
        try trapHandlers.start(TrapHandlers(interrupt: onInterrupt, trap: onTrap, nonMaskable: onNonMaskable,
                                            beforeReturn: onBeforeReturn))
    } catch {
        return report("trap handlers", false)
    }
    // The guard of CPU 0's stack is not unmapped before the final tables are there. The
    // test does it, so that an overflow faults, also the one that panicForTest makes.
    for number: UInt64 in 0..<4 { remap(boot_stack_low() - StackSlot.stackSize + 4096 * number, nil) }
    testTraps()
    testFixups()
    testInterrupts(&context)
    testSwitch()
    testTableSwitch()
    testUserMode()
    testStart()
}
#endif
