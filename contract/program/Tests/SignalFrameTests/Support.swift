// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Foundation
import KernelFoundation
import Signals
import Testing
@testable import SignalFrame

// `Core`, which has `FaultRefusal`, calls up for these. Nothing here reaches them.
@_cdecl("console_write") func hostConsoleWrite(_ bytes: UnsafePointer<UInt8>, _ count: Int) {}
@_cdecl("memory_allocate") func hostAllocate(_ size: Int, _ alignment: Int) -> UnsafeMutableRawPointer? {
    UnsafeMutableRawPointer.allocate(byteCount: size, alignment: alignment)
}
@_cdecl("memory_free") func hostFree(_ memory: UnsafeMutableRawPointer, _ size: Int, _ alignment: Int) { memory.deallocate() }
@_cdecl("stack_of") func hostStack(_ address: UInt64) -> memory_range { memory_range(low: 0, high: 0) }
@_cdecl("panic_begins") func hostPanicBegins() -> Bool { true }
@_cdecl("panic_reported") func hostPanicReported() {}
@_cdecl("interrupts_on_again") func hostInterruptsOnAgain() {}
@_cdecl("lock_check") func hostLockCheck(_ rank: UInt8, _ taken: Bool) {}

/// A piece of a program's memory, at `base`. Everything else faults.
struct Memory: FrameMemory {
    static var base: UInt64 { 0x7000_0000 }
    static var size: Int { 0x20000 }
    var bytes = [UInt8](repeating: 0xcc, count: Memory.size)

    private func offset(_ address: UInt64, _ count: Int) throws(Errno) -> Int {
        guard address >= Self.base, address - Self.base <= UInt64(Self.size - count) else { throw .EFAULT }
        return Int(address - Self.base)
    }

    mutating func write(_ source: RawSpan, to address: UInt64) throws(Errno) {
        let at = try offset(address, source.byteCount)
        for index in 0..<source.byteCount { bytes[at + index] = source.unsafeLoad(fromByteOffset: index, as: UInt8.self) }
    }

    mutating func read(into destination: inout MutableRawSpan, from address: UInt64) throws(Errno) {
        let at = try offset(address, destination.byteCount)
        for index in 0..<destination.byteCount {
            destination.storeBytes(of: bytes[at + index], toByteOffset: index, as: UInt8.self)
        }
    }

    func word(_ address: UInt64, _ count: Int = 8) -> UInt64 {
        let at = Int(address - Self.base)
        return (0..<count).reduce(0) { $0 | UInt64(bytes[at + $1]) << (8 * $1) }
    }

    mutating func set(_ address: UInt64, _ value: UInt64, _ count: Int = 8) {
        let at = Int(address - Self.base)
        for index in 0..<count { bytes[at + index] = UInt8(truncatingIfNeeded: value >> (8 * index)) }
    }
}

/// Stock's lines, as tests/oracle/signals.sh recorded them.
func recorded(_ isa: String) throws -> [String] {
    let file = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "stock-\(isa).txt")
    return try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map(String.init)
}

/// The words of the recorded line that begins with `start`, after it.
func words(_ isa: String, _ start: String) throws -> [String] {
    let line = try #require(try recorded(isa).first { $0.hasPrefix(start + " ") }, "no line \(start)")
    return line.dropFirst(start.count).split(separator: " ").map(String.init)
}

/// The number after `name` in the recorded line that begins with `start`.
func number(_ isa: String, _ start: String, _ name: String) throws -> Int64 {
    let all = try words(isa, start)
    let at = try #require(all.firstIndex(of: name), "no \(name) after \(start)")
    let text = all[at + 1]
    return try #require(text.hasPrefix("0x") ? Int64(text.dropFirst(2), radix: 16) : Int64(text))
}

/// A `SIGUSR1` that `kill` sent, as the recording's first test has it.
func request(flags: SignalFlags = .information, stack: AlternateStack = .none) -> FrameRequest {
    var info = SignalInfo(Signal(30)!, .user)
    info.process = 7
    info.user = 8
    return FrameRequest(info: info, action: SignalAction(handler: 0x1234_5678, flags: flags), mask: .none,
                        stack: stack, code: 0x9000)
}

/// The errno of a `sigreturn`, 0 where it was accepted.
func errno<Registers>(_ body: () throws(ReturnFailure) -> Restored<Registers>) -> Int64 {
    do throws(ReturnFailure) {
        return try body().error.map { Int64($0.rawValue) } ?? 0
    } catch {
        return Int64(error.errno.rawValue)
    }
}
