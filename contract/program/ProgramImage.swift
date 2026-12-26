// SPDX-License-Identifier: BSD-2-Clause
#if hasFeature(Embedded)
import Arch
import Core
import KernelFoundation
import Processes

// The start of a FreeBSD program in its new memory, `ProgramFormat.start`
// (docs/lld/process-lifecycle.md, Execve, step 5): the page that the kernel shares with all
// programs, the stack with what is on it, and the registers that it starts with.

#if arch(x86_64)
private typealias Layout = AMD64Layout

/// `__vdso_sigcode` of sys/amd64/amd64/sigtramp.S.
private var signalCode: InlineArray<22, UInt8> {
    [0xff, 0x14, 0x24,                          // call *SIGF_HANDLER(%rsp)
     0x48, 0x8d, 0x7c, 0x24, 0x10,              // lea SIGF_UC(%rsp), %rdi
     0x6a, 0x00,                                // pushq $0
     0x48, 0xc7, 0xc0, 0xa1, 0x01, 0x00, 0x00,  // movq $SYS_sigreturn, %rax
     0x0f, 0x05,                                // syscall
     0xf4, 0xeb, 0xfd]                          // 0: hlt; jmp 0b
}
#elseif arch(arm64)
private typealias Layout = ARM64Layout

/// `sigcode` of sys/arm64/arm64/sigtramp.S.
private var signalCode: InlineArray<32, UInt8> {
    [0x00, 0x01, 0x3f, 0xd6,  // blr x8
     0xe0, 0x03, 0x00, 0x91,  // mov x0, sp
     0x00, 0x40, 0x01, 0x91,  // add x0, x0, #SF_UC
     0x28, 0x34, 0x80, 0xd2,  // 1: mov x8, #SYS_sigreturn
     0x01, 0x00, 0x00, 0xd4,  // svc 0
     0x28, 0x00, 0x80, 0xd2,  // mov x8, #SYS_exit
     0x01, 0x00, 0x00, 0xd4,  // svc 0
     0xfc, 0xff, 0xff, 0x17]  // b 1b
}
#elseif arch(riscv64)
private typealias Layout = RISCV64Layout

/// `sigcode` of sys/riscv/riscv/sigtramp.S, with the compressed instructions.
private var signalCode: InlineArray<22, UInt8> {
    [0x0a, 0x85,              // mv a0, sp
     0x13, 0x05, 0x05, 0x05,  // addi a0, a0, SF_UC
     0x93, 0x02, 0x10, 0x1a,  // 1: li t0, SYS_sigreturn
     0x73, 0x00, 0x00, 0x00,  // ecall
     0x85, 0x42,              // li t0, SYS_exit
     0x73, 0x00, 0x00, 0x00,  // ecall
     0xcd, 0xbf]              // j 1b
}
#endif

/// Where in the shared page the signal code and the timekeeping are. The timekeeping is all
/// zeros, a version that libc does not know, so that it asks the kernel.
private var timekeepOffset: UInt64 { 512 }
private var pageBytes: UInt64 { 4096 }

private let sharedPage = Late<Use<MemoryObject>>()

/// What the kernel takes of a program that is started.
public var freebsdExecveBounds: ExecveBounds {
    ExecveBounds(
        arguments: Int(Layout.ARG_MAX), path: Int(Layout.PATH_MAX), text: Layout.MAXTSIZ, data: Layout.MAXDSIZ,
        stack: Layout.MAXSSIZ)
}

/// Makes the page that all programs share. At boot, before the format is set. `ENOMEM`.
public func makeSharedPage(_ context: inout Sleepable) throws(Errno) {
    let object = try MemoryObject.make(.anonymous, pages: 1)
    do throws(Errno) {
        try object.withPage(0, .write, &context) { bytes in
            for index in 0..<bytes.byteCount { bytes.storeBytes(of: 0, toByteOffset: index, as: UInt8.self) }
            let code = signalCode
            for index in 0..<code.count { bytes.storeBytes(of: code[index], toByteOffset: index, as: UInt8.self) }
        }
    } catch {
        object.end(&context)
        throw error
    }
    try sharedPage.start(object)
}

extension ProgramArguments: ProgramStrings {}

/// The new program's memory, which no thread runs in yet.
private struct NewMemory: FrameMemory, ~Copyable {
    let space: Use<AddressSpace>
    var context: Sleepable

    mutating func write(_ bytes: RawSpan, to address: UInt64) throws(Errno) {
        try space.object.write(bytes, at: address, &context)
    }

    /// Nothing reads it back.
    mutating func read(into bytes: inout MutableRawSpan, from address: UInt64) throws(Errno) { throw .EFAULT }

    consuming func finish() -> Sleepable {
        var context = context
        space.end(&context)
        return context
    }
}

/// The shared page's place and the stack's upper end.
private struct Mapped: BitwiseCopyable {
    var shared: UInt64
    var stackTop: UInt64
    var stackProtection: Protection
}

private func stockProtection(_ bits: UInt8) -> Protection {
    #if arch(x86_64)
    let usual = Protection.all
    #else
    let usual = Protection.read.union(.write)
    #endif
    return bits == 0 ? usual : Protection(rawValue: bits) ?? usual
}

/// `elf64_map_insert` of the shared page and `exec_map_stack`.
@inline(never) private func mapSharedPageAndStack(
    _ program: ProgramStart, _ space: borrowing Use<AddressSpace>, _ context: inout Sleepable
) throws(Errno) -> Mapped {
    // The last page of a program's memory, and the stack below it, as stock without ASLR.
    let last = AddressSpace.endPage - 1
    let heapEnd = min((program.heapEnd + pageBytes - 1) / pageBytes, last)
    let protection = Protection.read.union(.execute)
    var shared = MapRequest<KernelWorld>(.exclusive(last), pages: 1, protection)
    if program.randomise.contains(.sharedPage) && heapEnd < last - 1 {
        // With a guard where it would be, and anywhere above what the heap may take.
        var guardPage = MapRequest<KernelWorld>(.exclusive(last), pages: 1, .none)
        guardPage.maximum = .none
        guardPage.contents = .guardPages
        _ = try space.object.map(guardPage, &context)
        shared.place = .anywhere(hint: heapEnd + randomWord(&context) % (last - 1 - heapEnd))
    }
    shared.maximum = protection
    shared.isShared = true
    shared.object = sharedPage.value.share()
    let sharedAt = try space.object.map(shared, &context)

    let pages = max(program.stackSize / pageBytes, 2)
    var top = last
    if program.randomise.contains(.stack) && heapEnd + pages < last {
        top = heapEnd + pages + randomWord(&context) % (last - heapEnd - pages)
    }
    let usual = stockProtection(program.stackProtection)
    var stack = MapRequest<KernelWorld>(.anywhere(hint: top - pages), pages: pages, usual)
    if !program.randomise.contains(.stack) { stack.place = .exclusive(top - pages) }
    stack.contents = .stack(guardPages: 1, isMain: true)
    let first = try space.object.map(stack, &context)
    var stackTop = first + pages * pageBytes
    // Stock moves the start within the page too.
    if program.randomise.contains(.stack) { stackTop -= (randomWord(&context) % pageBytes) & ~7 }
    return Mapped(shared: sharedAt, stackTop: stackTop, stackProtection: usual)
}

private func values(
    _ program: ProgramStart, _ mapped: Mapped, _ context: inout Sleepable
) -> AuxiliaryValues {
    var values = AuxiliaryValues()
    values.programHeaders = program.programHeaders
    values.headerCount = UInt64(program.headerCount)
    values.entry = program.programEntry
    values.base = program.base
    values.flags = UInt64(program.flags)
    values.release = Layout.__FreeBSD_version
    values.processors = UInt64(KernelWorld().cpuCount)
    values.timekeep = mapped.shared + timekeepOffset
    values.stackProtection = UInt64(mapped.stackProtection.rawValue)
    values.stackLimit = program.stackLimit
    values.pageSizeCount = Int(Layout.MAXPAGESIZES)
    // What every processor that we run on has. The rest of stock's words say nothing.
    #if arch(arm64)
    values.capabilities[0] = Layout.HWCAP_FP | Layout.HWCAP_ASIMD
    values.capabilityWords = 4
    #elseif arch(riscv64)
    values.capabilities[0] = Layout.HWCAP_ISA_G | Layout.HWCAP_ISA_C
    values.capabilityWords = 1
    #endif
    for index in 0..<8 { values.canary[index] = randomWord(&context) }
    return values
}

/// The registers of `exec_setregs`. All others are zero, as the frame came.
private func set(_ frame: inout TrapFrame, entry: UInt64, stack: UInt64) {
    #if arch(x86_64)
    frame.rip = entry
    frame.rsp = ((stack - 8) & ~0xf) + 8
    frame.rdi = stack
    #elseif arch(arm64)
    frame.x.0 = stack
    frame.sp = stack & ~0xf
    frame.lr = entry
    frame.elr = entry
    #elseif arch(riscv64)
    frame.a.0 = stack
    frame.sp = stack & ~0xf
    frame.ra = entry
    frame.sepc = entry
    #endif
}

/// `ProgramFormat.start`. Returns the address of the signal code.
public func startFreeBSDProgram(
    _ program: inout ProgramStart, _ arguments: inout ProgramArguments, _ path: borrowing Table<UInt8>,
    _ space: borrowing Use<AddressSpace>, _ frame: inout TrapFrame, _ context: inout Sleepable
) throws(Errno) -> UInt64 {
    let mapped = try mapSharedPageAndStack(program, space, &context)
    let found = values(program, mapped, &context)
    var memory = NewMemory(space: space.share(), context: context)
    let stack: UInt64
    do throws(Errno) {
        stack = try writeProgramStack(
            top: mapped.stackTop, arguments, path: path.contiguousBytes, found, &memory)
    } catch {
        context = memory.finish()
        throw error
    }
    context = memory.finish()
    set(&frame, entry: program.entry, stack: stack)
    return mapped.shared
}
#endif
