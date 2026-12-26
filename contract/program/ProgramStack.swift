// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// What a new program finds on its stack: `exec_copyout_strings`,
// `__elfN(freebsd_copyout_auxargs)` and `__elfN(freebsd_fixup)` of FreeBSD. From the top:
// `ps_strings`, the program's path, the canary, the page sizes, the strings, the auxiliary
// vector, the two vectors of pointers, and the number of arguments, where the program's
// stack begins. Bytes and numbers only, so that it is tested on the build machine.

/// The arguments and the environment, each string with its zero, the arguments first.
public protocol ProgramStrings: ~Copyable {
    var argumentCount: Int { get }
    var environmentCount: Int { get }
    /// The bytes of all the strings.
    var count: Int { get }
    borrowing func byte(at index: Int) -> UInt8
    borrowing func copy(from offset: Int, into bytes: inout MutableRawSpan) -> Int
}

/// What the kernel tells a new program beside its strings.
public struct AuxiliaryValues: BitwiseCopyable, Sendable {
    public var programHeaders: UInt64 = 0
    public var headerCount: UInt64 = 0
    public var entry: UInt64 = 0
    public var base: UInt64 = 0
    public var flags: UInt64 = 0
    public var release: UInt64 = 0
    public var processors: UInt64 = 1
    public var timekeep: UInt64 = 0
    public var stackProtection: UInt64 = 0
    /// `AT_HWCAP` to `AT_HWCAP4`, of which an ISA has 0, 1 or 4.
    public var capabilities = InlineArray<4, UInt64>(repeating: 0)
    public var capabilityWords = 0
    public var bsdFlags: UInt64 = 0
    public var stackLimit: UInt64 = 0
    /// `MAXPAGESIZES` of the ISA.
    public var pageSizeCount = 3
    public var canary = InlineArray<8, UInt64>(repeating: 0)
    public init() {}
}

/// The most entries that the vector has room for: `AT_COUNT`.
private var vectorEntries: UInt64 { AMD64Layout.AT_COUNT }
private var entryBytes: UInt64 { 16 }

private func down(_ value: UInt64) -> UInt64 { value & ~7 }

/// Where the parts go.
private struct Places: BitwiseCopyable {
    var strings, path, canary, pageSizes, stringBytes, vector, auxiliary, count: UInt64
}

private func places(
    top: UInt64, strings: UInt64, pointers: UInt64, path: UInt64, pageSizeCount: Int
) -> Places {
    let psStrings = top &- AMD64Layout.ps_strings.size
    var at = psStrings
    var pathAt: UInt64 = 0
    if path != 0 {
        at = down(at &- path)
        pathAt = at
    }
    at &-= 64
    let canary = at
    at = down(at &- UInt64(pageSizeCount) * 8)
    let pageSizes = at
    at = down(at &- strings)
    let stringBytes = at
    let auxiliary = down(at &- vectorEntries * entryBytes)
    let vector = auxiliary &- pointers * 8
    return Places(
        strings: psStrings, path: pathAt, canary: canary, pageSizes: pageSizes, stringBytes: stringBytes,
        vector: vector, auxiliary: auxiliary, count: vector &- 8)
}

/// Writes all of it below `top`, the upper end of the stack. Returns where the number of
/// arguments is, which is what the program's first register has. `path` ends with its zero,
/// and is empty where there is none. `EFAULT`, `ENOMEM`: the stack does not take it.
public func writeProgramStack<S: ProgramStrings & ~Copyable, M: FrameMemory & ~Copyable>(
    top: UInt64, _ strings: borrowing S, path: RawSpan, _ values: AuxiliaryValues, _ memory: inout M
) throws(Errno) -> UInt64 {
    let pointers = UInt64(strings.argumentCount) + UInt64(strings.environmentCount) + 2
    let at = places(
        top: top, strings: UInt64(strings.count), pointers: pointers, path: UInt64(path.byteCount),
        pageSizeCount: values.pageSizeCount)
    // No alignment of the strings' end is asked for: below a stack's mapping nothing is.
    if at.count > top { throw .EFAULT }
    if path.byteCount != 0 { try memory.write(path, to: at.path) }
    try memory.write(values.canary.span.bytes, to: at.canary)
    // The one size that we use.
    try memory.put(4096, at: at.pageSizes)
    try memory.zero(UInt64(values.pageSizeCount - 1) * 8, at: at.pageSizes &+ 8)
    try writeStrings(strings, at: at.stringBytes, &memory)
    let environment = try writeVectors(strings, at, &memory)
    try writeAuxiliary(strings, at, environment: environment, values, path: path.byteCount != 0, &memory)
    typealias P = AMD64Layout.ps_strings
    try memory.put(at.vector, at: at.strings &+ P.ps_argvstr)
    try memory.put(UInt64(strings.argumentCount), at: at.strings &+ P.ps_nargvstr)
    try memory.put(environment, at: at.strings &+ P.ps_envstr)
    try memory.put(UInt64(strings.environmentCount), at: at.strings &+ P.ps_nenvstr)
    try memory.put(UInt64(strings.argumentCount), at: at.count)
    return at.count
}

@inline(never) private func writeStrings<S: ProgramStrings & ~Copyable, M: FrameMemory & ~Copyable>(
    _ strings: borrowing S, at address: UInt64, _ memory: inout M
) throws(Errno) {
    var piece = InlineArray<64, UInt64>(repeating: 0)
    var done = 0
    while done < strings.count {
        var span = piece.mutableSpan
        var bytes = span.mutableBytes
        let count = strings.copy(from: done, into: &bytes)
        try memory.write(piece.span.bytes.extracting(0..<count), to: address &+ UInt64(done))
        done += count
    }
}

/// The two vectors with their null pointers. Returns where the environment's begins.
@inline(never) private func writeVectors<S: ProgramStrings & ~Copyable, M: FrameMemory & ~Copyable>(
    _ strings: borrowing S, _ at: Places, _ memory: inout M
) throws(Errno) -> UInt64 {
    var vector = at.vector
    var offset = 0
    let environment = at.vector &+ UInt64(strings.argumentCount + 1) * 8
    let counts: InlineArray<2, Int> = [strings.argumentCount, strings.environmentCount]
    for which in 0..<2 {
        for _ in 0..<counts[which] {
            try memory.put(at.stringBytes &+ UInt64(offset), at: vector)
            while strings.byte(at: offset) != 0 { offset += 1 }
            offset += 1
            vector &+= 8
        }
        try memory.put(0, at: vector)
        vector &+= 8
    }
    return environment
}

/// Stock copies out the whole of its `AT_COUNT` entries, with zeros after `AT_NULL`.
@inline(never) private func writeAuxiliary<S: ProgramStrings & ~Copyable, M: FrameMemory & ~Copyable>(
    _ strings: borrowing S, _ at: Places, environment: UInt64, _ values: AuxiliaryValues, path: Bool,
    _ memory: inout M
) throws(Errno) {
    typealias L = AMD64Layout
    var next = at.auxiliary
    func put(_ type: UInt64, _ value: UInt64, _ memory: inout M) throws(Errno) {
        try memory.put(type, at: next)
        try memory.put(value, at: next &+ 8)
        next &+= entryBytes
    }
    try put(L.AT_PHDR, values.programHeaders, &memory)
    try put(L.AT_PHENT, 56, &memory)
    try put(L.AT_PHNUM, values.headerCount, &memory)
    try put(L.AT_PAGESZ, 4096, &memory)
    try put(L.AT_FLAGS, 0, &memory)
    try put(L.AT_ENTRY, values.entry, &memory)
    try put(L.AT_BASE, values.base, &memory)
    try put(L.AT_EHDRFLAGS, values.flags, &memory)
    if path { try put(L.AT_EXECPATH, at.path, &memory) }
    try put(L.AT_OSRELDATE, values.release, &memory)
    try put(L.AT_CANARY, at.canary, &memory)
    try put(L.AT_CANARYLEN, 64, &memory)
    try put(L.AT_NCPUS, values.processors, &memory)
    try put(L.AT_PAGESIZES, at.pageSizes, &memory)
    try put(L.AT_PAGESIZESLEN, UInt64(values.pageSizeCount) * 8, &memory)
    try put(L.AT_TIMEKEEP, values.timekeep, &memory)
    try put(L.AT_STACKPROT, values.stackProtection, &memory)
    let types: InlineArray<4, UInt64> = [L.AT_HWCAP, L.AT_HWCAP2, L.AT_HWCAP3, L.AT_HWCAP4]
    for index in 0..<values.capabilityWords { try put(types[index], values.capabilities[index], &memory) }
    try put(L.AT_BSDFLAGS, values.bsdFlags, &memory)
    try put(L.AT_ARGC, UInt64(strings.argumentCount), &memory)
    try put(L.AT_ARGV, at.vector, &memory)
    try put(L.AT_ENVC, UInt64(strings.environmentCount), &memory)
    try put(L.AT_ENVV, environment, &memory)
    try put(L.AT_PS_STRINGS, at.strings, &memory)
    // `round_page(vm_stacktop)`.
    try put(L.AT_USRSTACKBASE, (at.strings &+ L.ps_strings.size &+ 4095) & ~4095, &memory)
    try put(L.AT_USRSTACKLIM, values.stackLimit, &memory)
    try put(L.AT_NULL, 0, &memory)
    try memory.zero(at.auxiliary &+ vectorEntries * entryBytes &- next, at: next)
}
