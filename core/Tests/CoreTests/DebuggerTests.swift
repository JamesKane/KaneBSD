// SPDX-License-Identifier: BSD-2-Clause
import Core
import Testing

private func parse(_ line: String) -> DebugCommand { DebugCommand.parse(Array(line.utf8).span) }

@Suite struct DebuggerTests {
    @Test func commands() {
        #expect(parse("") == .empty && parse("   \t ") == .empty)
        #expect(parse("help") == .help && parse("  cpus  ") == .cpus && parse("threads") == .threads)
        #expect(parse("zones") == .zones && parse("frames") == .frames && parse("dmesg") == .dmesg)
        #expect(parse("c") == .goOn && parse("halt") == .halt)
        #expect(parse("bt") == .backtrace(cpu: nil) && parse("bt 1") == .backtrace(cpu: 1))
        #expect(parse("regs") == .registers(cpu: nil) && parse("regs 0x1f") == .registers(cpu: 31))
        #expect(parse("x 0x1000") == .examine(address: 0x1000, count: 1))
        #expect(parse("x 0XFFFFffc000000008 0x10") == .examine(address: 0xffff_ffc0_0000_0008, count: 16))
        #expect(parse("x 4096 512") == .examine(address: 4096, count: 512))
    }

    @Test func whatIsRefused() {
        #expect(parse("helps") == .unknown && parse("h") == .unknown && parse("continue") == .unknown)
        for line in ["help me", "c 1", "halt now", "bt x", "bt 256", "bt 1 2", "regs -1", "x", "x 0x", "x zz", "x 4097",
                     "x 0x10000000000000000", "x 99999999999999999999", "x 8 0", "x 8 513", "x 8 1 1", "x 8 b"] {
            #expect(parse(line) == .badArgument, "\(line)")
        }
    }

    /// The same walk as the reader's, over a memory that may say no.
    @Test func walksFrames() {
        func walk(_ memory: [UInt64: UInt64], from: UInt64, below: Bool = false) -> [UInt64] {
            var found: [UInt64] = []
            walkFrames(from: from, recordIsBelow: below, read: { memory[$0] }) { found.append($0) }
            return found
        }
        let two: [UInt64: UInt64] = [0x100: 0x200, 0x108: 11, 0x200: 0, 0x208: 22]
        #expect(walk(two, from: 0x100) == [11, 22])
        #expect(walk([0x0f0: 0, 0x0f8: 33], from: 0x100, below: true) == [33])
        #expect(walk(two, from: 0x104).isEmpty && walk(two, from: 0).isEmpty && walk([:], from: 0x100).isEmpty)
        // A chain to itself ends, and so does one in a circle.
        #expect(walk([0x100: 0x100, 0x108: 1], from: 0x100) == [1])
        #expect(walk([0x100: 0x200, 0x108: 1, 0x200: 0x100, 0x208: 2], from: 0x100).count == 64)
    }
}
