// SPDX-License-Identifier: BSD-2-Clause
import CFoundation
import Foundation
@testable import KernelFoundation
@testable import Machine

// What the kernel supplies to the foundation, for the tests.

/// What one test sees of the kernel around the machine graph. Tests run side by side, so
/// each that looks has its own.
final class Host: @unchecked Sendable {
    /// Allocations that succeed before one fails. Below zero: all do.
    var allocationsLeft = -1
    var liveAllocations = 0
    var lines: [String] = []

    @TaskLocal static var current: Host?
}

@_cdecl("console_write") func hostConsoleWrite(_ bytes: UnsafePointer<UInt8>, _ count: Int) {
    guard let host = Host.current, host.lines.count < 1000 else { return }
    host.lines.append(String(decoding: UnsafeBufferPointer(start: bytes, count: count), as: UTF8.self))
}
@_cdecl("memory_allocate") func hostAllocate(_ size: Int, _ alignment: Int) -> UnsafeMutableRawPointer? {
    precondition(size > 0 && size <= 65536, "no allocation is above 64 KiB")
    if let host = Host.current {
        if host.allocationsLeft == 0 { return nil }
        if host.allocationsLeft > 0 { host.allocationsLeft -= 1 }
        host.liveAllocations += 1
    }
    let memory = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: alignment)
    memory.initializeMemory(as: UInt8.self, repeating: 0xa5, count: size)
    return memory
}
@_cdecl("memory_free") func hostFree(_ memory: UnsafeMutableRawPointer, _ size: Int, _ alignment: Int) {
    Host.current?.liveAllocations -= 1
    memory.deallocate()
}
// Only a panic asks, and a test cannot make one: it would end the tests.
@_cdecl("stack_of") func hostStack(_ address: UInt64) -> memory_range { memory_range(low: 0, high: 0) }
@_cdecl("panic_begins") func hostPanicBegins() -> Bool { true }
@_cdecl("panic_reported") func hostPanicReported() {}
@_cdecl("interrupts_on_again") func hostInterruptsOnAgain() {}
@_cdecl("lock_check") func hostLockCheck(_ rank: UInt8, _ taken: Bool) {}

/// Physical memory that holds a few pieces, each at its address.
struct Memory: FirmwareMemory {
    struct Piece {
        var address: UInt64
        var bytes: [UInt8]
    }
    private(set) var pieces: [Piece]
    /// All the pieces, one after another.
    private let storage: UnsafeMutableRawBufferPointer
    private let offsets: [Int]

    private final class Owner { let storage: UnsafeMutableRawBufferPointer
        init(_ storage: UnsafeMutableRawBufferPointer) { self.storage = storage }
        deinit { storage.deallocate() }
    }
    private let owner: Owner

    init(_ pieces: [Piece]) {
        self.pieces = pieces
        var offsets: [Int] = []
        var total = 0
        for piece in pieces {
            offsets.append(total)
            total += piece.bytes.count
        }
        storage = .allocate(byteCount: max(total, 1), alignment: 16)
        for (piece, offset) in zip(pieces, offsets) {
            UnsafeMutableRawBufferPointer(rebasing: storage[offset..<offset + piece.bytes.count]).copyBytes(from: piece.bytes)
        }
        self.offsets = offsets
        owner = Owner(storage)
    }

    /// The records of a file that tests/corpus/dump-acpi.py wrote. The first is the root
    /// pointer.
    static func records(_ file: [UInt8]) -> [Piece] {
        var pieces: [Piece] = []
        var at = 0
        func number(_ offset: Int, _ count: Int) -> UInt64 {
            (0..<count).reduce(0) { $0 | UInt64(file[offset + $1]) << (8 * $1) }
        }
        while at + 12 <= file.count {
            let address = number(at, 8), length = Int(number(at + 8, 4))
            pieces.append(Piece(address: address, bytes: Array(file[at + 12..<at + 12 + length])))
            at += 12 + length
        }
        return pieces
    }

    @_lifetime(borrow self)
    func bytes(at address: Address<Physical>, count: Int) -> RawSpan? {
        for (piece, offset) in zip(pieces, offsets) where address.rawValue >= piece.address
            && address.rawValue - piece.address <= UInt64(piece.bytes.count) {
            let start = Int(address.rawValue - piece.address)
            guard count >= 0, count <= piece.bytes.count - start else { continue }
            let span = RawSpan(_unsafeStart: storage.baseAddress! + offset + start, byteCount: count)
            return _overrideLifetime(span, borrowing: self)
        }
        return nil
    }
}

/// What a test hands to the machine graph.
struct Firmware {
    var isa: Isa
    var bootCpu: UInt64 = 0
    var deviceTree: [UInt8]? = nil
    /// ACPI's tables. The first piece is the root pointer.
    var acpi: [Memory.Piece]? = nil
    var console: String? = nil
    var order: String? = nil
}

func text(_ message: borrowing Message) -> String {
    var line = message.line
    line.end()
    return String(decoding: (0..<line.count - 1).map { line.bytes[$0] }, as: UTF8.self)
}

extension Resolved {
    borrowing func lines() -> [String] {
        var lines: [String] = []
        report { lines.append(text($0)) }
        return lines
    }
}

/// A copy of just the bytes, so that a read past their end is seen by a checker.
private final class Copy {
    let bytes: UnsafeMutableRawBufferPointer
    init(_ source: [UInt8]) {
        bytes = .allocate(byteCount: source.count, alignment: 8)
        bytes.copyBytes(from: source)
    }
    deinit { bytes.deallocate() }
    var span: RawSpan {
        @_lifetime(borrow self) borrowing get {
            _overrideLifetime(RawSpan(_unsafeBytes: UnsafeRawBufferPointer(bytes)), borrowing: self)
        }
    }
}

/// Resolves the machine and hands it to `body`.
func resolved<R>(_ firmware: Firmware, corrections: [CorrectionEntry] = [],
                 _ body: (borrowing Resolved) throws -> R) throws -> R {
    let memory = Memory(firmware.acpi ?? [])
    let rsdp = firmware.acpi.map { Address<Physical>($0.first?.address ?? 0) }
    let tree = Copy(firmware.deviceTree ?? [])
    let console = Copy(Array((firmware.console ?? "").utf8))
    let order = Copy(Array((firmware.order ?? "").utf8))
    let machine = try resolveMachine(
        isa: firmware.isa, bootCpu: firmware.bootCpu, rsdp: rsdp,
        console: firmware.console == nil ? nil : console.span, order: firmware.order == nil ? nil : order.span,
        deviceTree: firmware.deviceTree == nil ? nil : tree.span, memory: memory, corrections: corrections.span)
    return try withExtendedLifetime((tree, console, order)) { try body(machine) }
}

func report(_ firmware: Firmware, corrections: [CorrectionEntry] = []) throws -> [String] {
    try resolved(firmware, corrections: corrections) { $0.lines() }
}

/// The repository's directory.
let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().path

func corpus(_ name: String) throws -> [UInt8] {
    Array(try Data(contentsOf: URL(fileURLWithPath: "\(repository)/tests/corpus/\(name)")))
}
