// SPDX-License-Identifier: BSD-2-Clause
// What a new program finds on its stack, against the rules that
// `exec_copyout_strings` and `freebsd_copyout_auxargs` of FreeBSD follow.
import Foundation
import KernelFoundation
import Testing
@testable import SignalFrame

private struct Strings: ProgramStrings {
    let arguments, environment: [String]
    private var bytes: [UInt8] { (arguments + environment).flatMap { Array($0.utf8) + [0] } }
    var argumentCount: Int { arguments.count }
    var environmentCount: Int { environment.count }
    var count: Int { bytes.count }
    func byte(at index: Int) -> UInt8 { bytes[index] }
    func copy(from offset: Int, into destination: inout MutableRawSpan) -> Int {
        let all = bytes
        let wanted = max(min(destination.byteCount, all.count - offset), 0)
        for index in 0..<wanted { destination.storeBytes(of: all[offset + index], toByteOffset: index, as: UInt8.self) }
        return wanted
    }
}

private var top: UInt64 { Memory.base + UInt64(Memory.size) }

private struct Stack {
    var memory = Memory()
    var at: UInt64 = 0
    let strings: Strings
    var vector: [(type: UInt64, value: UInt64)] = []

    func text(_ address: UInt64) -> String {
        var at = Int(address - Memory.base)
        var found: [UInt8] = []
        while memory.bytes[at] != 0 {
            found.append(memory.bytes[at])
            at += 1
        }
        return String(decoding: found, as: UTF8.self)
    }

    func value(_ type: UInt64) -> UInt64? { vector.first { $0.type == type }?.value }
}

private func written(
    _ arguments: [String], _ environment: [String], path: String = "/bin/x", capabilities: Int = 0
) throws -> Stack {
    var values = AuxiliaryValues()
    values.entry = 0x40_1000
    values.release = 1600033
    values.capabilityWords = capabilities
    values.pageSizeCount = 3
    for index in 0..<8 { values.canary[index] = UInt64(index) + 1 }
    var stack = Stack(strings: Strings(arguments: arguments, environment: environment))
    let name = path.isEmpty ? [] : Array(path.utf8) + [0]
    stack.at = try writeProgramStack(top: top, stack.strings, path: name.span.bytes, values, &stack.memory)
    var at = stack.at + 8 * UInt64(arguments.count + environment.count + 3)
    while stack.memory.word(at) != AMD64Layout.AT_NULL {
        stack.vector.append((stack.memory.word(at), stack.memory.word(at + 8)))
        at += 16
    }
    return stack
}

struct ProgramStackTests {
    @Test func theVectorsAndTheStrings() throws {
        let stack = try written(["sh", "-c", "a longer argument than the others"], ["HOME=/root", "A="])
        #expect(stack.memory.word(stack.at) == 3)
        let argv = stack.at + 8
        for (index, text) in stack.strings.arguments.enumerated() {
            #expect(stack.text(stack.memory.word(argv + 8 * UInt64(index))) == text)
        }
        #expect(stack.memory.word(argv + 24) == 0)
        let envp = argv + 32
        for (index, text) in stack.strings.environment.enumerated() {
            #expect(stack.text(stack.memory.word(envp + 8 * UInt64(index))) == text)
        }
        #expect(stack.memory.word(envp + 16) == 0)
        typealias L = AMD64Layout
        #expect(stack.value(L.AT_ARGC) == 3)
        #expect(stack.value(L.AT_ARGV) == argv)
        #expect(stack.value(L.AT_ENVC) == 2)
        #expect(stack.value(L.AT_ENVV) == envp)
        let strings = try #require(stack.value(L.AT_PS_STRINGS))
        #expect(strings == top - 32)
        #expect(stack.memory.word(strings) == argv)
        #expect(stack.memory.word(strings + 8, 4) == 3)
        #expect(stack.memory.word(strings + 16) == envp)
        #expect(stack.memory.word(strings + 24, 4) == 2)
    }

    @Test func theOrderFromTheTop() throws {
        let stack = try written(["one"], [], path: "/bin/one")
        typealias L = AMD64Layout
        let path = try #require(stack.value(L.AT_EXECPATH))
        let canary = try #require(stack.value(L.AT_CANARY))
        let sizes = try #require(stack.value(L.AT_PAGESIZES))
        #expect(stack.text(path) == "/bin/one")
        // Nine bytes, and down to a multiple of eight.
        #expect(path == (top - 32 - 9) & ~7)
        #expect(canary == path - 64)
        #expect(stack.value(L.AT_CANARYLEN) == 64)
        #expect(stack.memory.word(canary) == 1 && stack.memory.word(canary + 56) == 8)
        #expect(sizes == canary - 24)
        #expect(stack.value(L.AT_PAGESIZESLEN) == 24)
        #expect(stack.memory.word(sizes) == 4096 && stack.memory.word(sizes + 8) == 0)
        let first = stack.memory.word(stack.at + 8)
        #expect(first == (sizes - 4) & ~7)
        // `AT_COUNT` entries are below the strings, and the vectors below those.
        let auxiliary = first - 40 * 16
        #expect(auxiliary == stack.at + 8 * 4)
        #expect(stack.value(L.AT_USRSTACKBASE) == top)
    }

    @Test func theTypesInStocksOrder() throws {
        let plain: [UInt64] = [3, 4, 5, 6, 8, 9, 7, 24, 15, 18, 16, 17, 19, 20, 21, 22, 23, 27, 28, 29, 30, 31, 32, 35, 36]
        #expect(try written(["a"], []).vector.map(\.type) == plain)
        var four = plain
        four.insert(contentsOf: [25, 26, 38, 39], at: 17)
        #expect(try written(["a"], [], capabilities: 4).vector.map(\.type) == four)
        #expect(try written(["a"], [], path: "").value(AMD64Layout.AT_EXECPATH) == nil)
    }

    @Test func aStackThatIsTooSmallFaults() {
        let long = [String](repeating: String(repeating: "a", count: 1024), count: 200)
        #expect(throws: Errno.EFAULT) { try written(long, []) }
    }
}
