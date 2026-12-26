// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation
import Signals

// FreeBSD's frame for a signal's handler, and what `sigreturn` accepts of one
// (docs/lld/process-lifecycle.md, Delivery). Plain words and bytes, so that the frames of
// all three ISAs are tested on the build machine. The layouts are generated.

/// The program's memory, as a frame is written to it and read back. `EFAULT`.
public protocol FrameMemory: ~Copyable {
    mutating func write(_ bytes: RawSpan, to address: UInt64) throws(Errno)
    mutating func read(into bytes: inout MutableRawSpan, from address: UInt64) throws(Errno)
}

extension FrameMemory where Self: ~Copyable {
    /// The low `count` bytes of `value`, as all three ISAs keep them.
    mutating func put(_ value: UInt64, _ count: Int = 8, at address: UInt64) throws(Errno) {
        let word = InlineArray<1, UInt64>(repeating: value)
        try write(word.span.bytes.extracting(0..<count), to: address)
    }

    mutating func get(_ count: Int = 8, at address: UInt64) throws(Errno) -> UInt64 {
        var word = InlineArray<1, UInt64>(repeating: 0)
        var span = word.mutableSpan
        var all = span.mutableBytes
        var bytes = all._mutatingExtracting(0..<count)
        try read(into: &bytes, from: address)
        return word[0]
    }

    /// A frame's padding holds nothing that was on the stack before.
    mutating func read(
        _ state: inout MutableSpan<UInt64>, words: Range<Int>, from address: UInt64
    ) throws(Errno) {
        var part = state._mutatingExtracting(words)
        var bytes = part.mutableBytes
        try read(into: &bytes, from: address)
    }

    mutating func zero(_ count: UInt64, at address: UInt64) throws(Errno) {
        let zeros = InlineArray<8, UInt64>(repeating: 0)
        var done: UInt64 = 0
        while done < count {
            let part = Int(min(count - done, 64))
            try write(zeros.span.bytes.extracting(0..<part), to: address &+ done)
            done += UInt64(part)
        }
    }
}

/// What a delivery puts into a frame, beside the registers.
public struct FrameRequest: BitwiseCopyable, Sendable {
    public var info: SignalInfo
    public var action: SignalAction
    /// What `sigreturn` puts back.
    public var mask: SignalSet
    public var stack: AlternateStack
    /// Where the handler returns to: it calls `sigreturn`.
    public var code: UInt64

    public init(info: SignalInfo, action: SignalAction, mask: SignalSet, stack: AlternateStack, code: UInt64) {
        self.info = info
        self.action = action
        self.mask = mask
        self.stack = stack
        self.code = code
    }

    /// The top of the alternate stack, where the frame goes there: `SA_ONSTACK`, and the
    /// program is not on it already.
    func alternateTop(_ stackPointer: UInt64) -> UInt64? {
        guard action.flags.contains(.onStack), stack.isEnabled, !stack.holds(stackPointer) else { return nil }
        return stack.address &+ stack.size
    }
}

/// Why `sigreturn` puts back nothing.
public struct ReturnFailure: Error, Equatable, Sendable {
    public var errno: Errno
    /// Stock also sends this, for a code selector that is not a program's.
    public var signal: SignalInfo?
    public init(_ errno: Errno, signal: SignalInfo? = nil) {
        self.errno = errno
        self.signal = signal
    }
}

/// What a frame that was accepted puts back.
public struct Restored<Registers: BitwiseCopyable> {
    public var registers: Registers
    public var mask: SignalSet
    /// arm64 and riscv64 put the registers back and then look at the records after the
    /// context. One that is wrong is an error after that, and the mask stays, as on stock.
    public var error: Errno? = nil
}

func read<M: FrameMemory & ~Copyable>(
    _ state: inout MutableSpan<UInt64>, words: Range<Int>, from address: UInt64, _ memory: inout M
) throws(Errno) {
    try memory.read(&state, words: words, from: address)
}

/// `siginfo_t` at `address`, where zeros are already.
func write<M: FrameMemory & ~Copyable>(
    _ info: SignalInfo, at address: UInt64, _ memory: inout M
) throws(Errno) {
    // The same on the three.
    typealias S = AMD64Layout.__siginfo
    try memory.put(UInt64(bitPattern: Int64(info.signal.rawValue)), 4, at: address &+ S.si_signo)
    try memory.put(UInt64(bitPattern: Int64(info.error)), 4, at: address &+ S.si_errno)
    try memory.put(UInt64(bitPattern: Int64(info.code.rawValue)), 4, at: address &+ S.si_code)
    try memory.put(UInt64(bitPattern: Int64(info.process)), 4, at: address &+ S.si_pid)
    try memory.put(UInt64(info.user), 4, at: address &+ S.si_uid)
    try memory.put(UInt64(bitPattern: Int64(info.status)), 4, at: address &+ S.si_status)
    try memory.put(info.address, at: address &+ S.si_addr)
    try memory.put(info.value, at: address &+ S.si_value)
    try memory.put(info.reason, at: address &+ S._reason)
}

/// `uc_sigmask` and `uc_stack`, whose offsets differ by ISA.
func writeContextHeader<M: FrameMemory & ~Copyable>(
    _ request: FrameRequest, stackPointer: UInt64, at context: UInt64, stackOffset: UInt64, _ memory: inout M
) throws(Errno) {
    try memory.put(request.mask.low, at: context)
    try memory.put(request.mask.high, at: context &+ 8)
    let report = request.stack.report(at: stackPointer)
    let stack = context &+ stackOffset
    try memory.put(report.address, at: stack &+ AMD64Layout.sigaltstack.ss_sp)
    try memory.put(report.size, at: stack &+ AMD64Layout.sigaltstack.ss_size)
    try memory.put(UInt64(bitPattern: Int64(report.flags)), 4, at: stack &+ AMD64Layout.sigaltstack.ss_flags)
}

func readMask<M: FrameMemory & ~Copyable>(_ context: UInt64, _ memory: inout M) throws(Errno) -> SignalSet {
    SignalSet(low: try memory.get(at: context), high: try memory.get(at: context &+ 8))
}

/// Stock copies the whole context first, so one that cannot be read is `EFAULT` before
/// anything is looked at. It is smaller than a page, so its two ends say that.
func probe<M: FrameMemory & ~Copyable>(_ context: UInt64, size: UInt64, _ memory: inout M) throws(ReturnFailure) {
    do throws(Errno) {
        _ = try memory.get(1, at: context)
        _ = try memory.get(1, at: context &+ size &- 1)
    } catch {
        throw ReturnFailure(error)
    }
}
