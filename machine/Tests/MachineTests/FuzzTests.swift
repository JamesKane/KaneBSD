// SPDX-License-Identifier: BSD-2-Clause
// Hostile descriptions: the corpus damaged, and made-up trees and tables. Whatever firmware
// says, the machine graph gives a graph, a fault or a refusal. A trap ends the tests; a
// loop is ended by the watchdog; both after the seed and the case have been said.
//
//   KANE_FUZZ_SECONDS  how long (3)
//   KANE_FUZZ_SEED     the seed (from the clock)
//   KANE_FUZZ_CASE     run this case only
//   KANE_FUZZ_TRACE    say each case before it runs, to find the one that traps
import Foundation
import Testing
@testable import KernelFoundation
@testable import Machine

private func say(_ line: String) { FileHandle.standardError.write(Data((line + "\n").utf8)) }

/// SplitMix64: the same numbers from the same seed on each machine.
private struct Random: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9e37_79b9_7f4a_7c15
        var word = state
        word = (word ^ word >> 30) &* 0xbf58_476d_1ce4_e5b9
        word = (word ^ word >> 27) &* 0x94d0_49bb_1331_11eb
        return word ^ word >> 31
    }
    mutating func below(_ count: Int) -> Int { count <= 0 ? 0 : Int(next() % UInt64(count)) }
    mutating func chance(_ oneIn: Int) -> Bool { below(oneIn) == 0 }
    mutating func one<Element>(_ elements: [Element]) -> Element { elements[below(elements.count)] }

    /// A number that is likely to be at some edge.
    mutating func number() -> UInt64 {
        switch below(8) {
        case 0: 0
        case 1: UInt64(below(8))
        case 2: .max - UInt64(below(16))
        case 3: UInt64(UInt32.max) - UInt64(below(16))
        case 4: 1 << UInt64(below(64))
        case 5: (1 << UInt64(below(64))) &- 1
        case 6: UInt64(below(0x10000))
        default: next()
        }
    }
}

private func damage(_ bytes: inout [UInt8], _ random: inout Random) {
    for _ in 0..<1 + random.below(random.chance(4) ? 40 : 4) {
        if bytes.isEmpty { return }
        let at = random.below(bytes.count)
        switch random.below(9) {
        case 0: bytes[at] ^= 1 << random.below(8)
        case 1: bytes[at] = UInt8(truncatingIfNeeded: random.number())
        case 2, 3:  // a word, in the tree's byte order or the tables'
            let size = random.one([2, 4, 4, 4, 8])
            let start = random.chance(4) ? at : at & ~3
            let value = random.number()
            let isBig = random.chance(2)
            for index in 0..<size where start + index < bytes.count {
                bytes[start + index] = UInt8(truncatingIfNeeded: value >> (8 * (isBig ? size - 1 - index : index)))
            }
        case 4:  // one more or one less
            bytes[at] &+= random.chance(2) ? 1 : 0xff
        case 5:  // a piece from elsewhere
            let count = 1 + random.below(min(64, bytes.count))
            let from = random.below(bytes.count - count + 1), to = random.below(bytes.count - count + 1)
            bytes.replaceSubrange(to..<to + count, with: Array(bytes[from..<from + count]))
        case 6:
            if random.chance(8) { bytes.removeLast(bytes.count - at) }
        case 7:  // a word of the tree's structure in another's place
            let word = little(UInt64(random.below(10)), 4).reversed()
            if at + 4 <= bytes.count { bytes.replaceSubrange(at & ~3..<(at & ~3) + 4, with: word) }
        default:  // a word from elsewhere
            if bytes.count >= 8 {
                let from = random.below(bytes.count / 4) * 4, to = random.below(bytes.count / 4) * 4
                bytes.replaceSubrange(to..<to + 4, with: Array(bytes[from..<from + 4]))
            }
        }
    }
}

// MARK: Made-up trees

private let compatibles = [
    "simple-bus", "simple-mfd", "arm,gic-v3", "arm,gic-v3-its", "riscv,cpu-intc", "riscv,plic0", "riscv,aplic",
    "riscv,imsics", "arm,armv8-timer", "arm,armv7-timer", "ns16550a", "snps,dw-apb-uart", "arm,pl011",
    "pci-host-ecam-generic", "arm,psci-1.0", "vendor,thing", "test,board",
]
private let names = ["cpus", "cpu@0", "cpu@1", "soc", "serial@0", "chosen", "aliases", "reserved-memory", "x", "psci",
                     "interrupt-controller@0", ""]
private let cellProperties = [
    "#address-cells", "#size-cells", "#interrupt-cells", "reg", "ranges", "interrupts", "interrupts-extended",
    "interrupt-parent", "interrupt-map", "msi-parent", "phandle", "linux,phandle", "clock-frequency",
    "timebase-frequency", "reg-shift", "reg-io-width", "size", "cpu",
]

private func madeUpProperty(_ random: inout Random) -> Property {
    switch random.below(8) {
    case 0: return strings("compatible", random.one(compatibles))
    case 1: return strings("status", random.one(["okay", "ok", "disabled", "reserved", ""]))
    case 2:
        return random.one([
            flag("interrupt-controller"), flag("ranges"), flag("msi-controller"), flag("no-map"),
            strings("device_type", random.one(["cpu", "memory"])), strings("enable-method", "psci"),
            strings("method", random.one(["smc", "hvc", "x"])), strings("mmu-type", "riscv,sv39"),
            strings("riscv,isa", random.one(["rv64imafdc_sstc", "rv64g_", "rv", "rv64___z_"])),
            strings("stdout-path", random.one(["/soc/serial@0", "serial0:1", "/", "//x/", ":", "/x@"])),
            strings("serial0", random.one(["/soc/serial@0", "/", "x"])),
            strings("interrupt-names", "virt", "phys", ""), strings("reg-names", "a", "b"),
        ])
    default:
        let name = random.one(cellProperties)
        let count = name.hasPrefix("#") || name.hasSuffix("phandle") ? (random.chance(8) ? random.below(4) : 1) : random.below(13)
        let values = (0..<count).map { _ -> UInt32 in
            random.chance(3) ? UInt32(truncatingIfNeeded: random.number()) : UInt32(random.below(6))
        }
        return list(name, values)
    }
}

private func madeUpNode(_ name: String, depth: Int, _ budget: inout Int, _ random: inout Random) -> TreeNode {
    var properties = (0..<random.below(8)).map { _ in madeUpProperty(&random) }
    if random.chance(2) { properties.insert(strings("compatible", random.one(compatibles)), at: 0) }
    var children: [TreeNode] = []
    let wanted = depth > 34 ? 0 : random.chance(20) ? 40 : random.below(depth < 3 ? 6 : 3)
    for _ in 0..<wanted where budget > 0 {
        budget -= 1
        children.append(madeUpNode(random.one(names), depth: depth + 1, &budget, &random))
    }
    return node(name, properties, children)
}

// MARK: Tables

/// Gives each table and the root pointer a right checksum again.
private func fixChecksums(_ pieces: inout [Memory.Piece]) {
    for index in pieces.indices {
        var bytes = pieces[index].bytes
        if index == 0 {
            guard bytes.count >= 36 else { continue }
            bytes[8] = 0
            bytes[8] = checksum(Array(bytes[0..<20]))
            bytes[32] = 0
            bytes[32] = checksum(Array(bytes[0..<36]))
        } else {
            guard bytes.count >= 36 else { continue }
            let length = (0..<4).reduce(0) { $0 | Int(bytes[4 + $1]) << (8 * $1) }
            guard length >= 10, length <= bytes.count else { continue }
            bytes[9] = 0
            bytes[9] = checksum(Array(bytes[0..<length]))
        }
        pieces[index].bytes = bytes
    }
}

private func madeUpMadt(_ random: inout Random) -> [UInt8] {
    let entries = (0..<random.below(random.chance(10) ? 600 : 20)).map { _ -> [UInt8] in
        let type = random.one([0, 1, 2, 3, 4, 5, 9, 10, 0x0b, 0x0b, 0x0c, 0x0e, 0x0f, 0x42]) as UInt8
        let usual: [UInt8: Int] = [0: 6, 1: 10, 2: 8, 3: 6, 4: 4, 5: 10, 9: 14, 10: 10, 0x0b: 78, 0x0c: 22, 0x0e: 14, 0x0f: 18]
        let count = random.chance(8) ? random.below(90) : usual[type] ?? 4
        var body = [UInt8](repeating: 0, count: count)
        for index in body.indices where random.chance(3) { body[index] = UInt8(truncatingIfNeeded: random.number()) }
        return entry(type, body)
    }
    return madt(entries, flags: UInt32(random.below(2)))
}

// MARK: One case

private struct Seeds {
    var trees: [[UInt8]]
    var tables: [[Memory.Piece]]

    init() throws {
        trees = try ["arm64-virt", "arm64-virt-el2", "riscv64-virt", "board-armada-3720-espressobin", "board-armada-388-gp"]
            .map { try corpus($0 + ".dtb") }
        trees.append(riscvTree(soc: [uart("serial@1000", at: 0x1000)]))
        tables = try ["amd64-q35", "arm64-virt", "arm64-virt-el2"].map { Memory.records(try corpus($0 + ".acpi")) }
        tables.append(acpiPieces([madt([localApic(0), ioApic(at: 0xfec0_0000, base: 0)]),
                                  spcr(generic(space: 1, 0x3f8), interruptType: 1, irq: 4), hpet(at: 0xfed0_0000)]))
    }

    func make(_ random: inout Random) -> Firmware {
        var firmware = Firmware(isa: random.one([.amd64, .arm64, .riscv64]))
        firmware.bootCpu = random.chance(4) ? random.number() : 0
        if random.chance(6) {
            firmware.console = random.one(["io:0x3f8", "mm:0x9000000,dt:pl011", "mm:", "mm:0xffffffffffffffff,rs:6", ",:,=",
                                           "io:99999999999999999999", "mm:0x10000000,rs:99,rw:3", "dt:pl011,mm:1"])
        }
        if random.chance(6) { firmware.order = random.one(["fdt", "acpi", "fdt,acpi", ",,", "x"]) }

        if firmware.isa != .amd64, firmware.isa == .riscv64 || random.chance(2) {
            if random.chance(2) {
                var budget = random.chance(20) ? 3000 : 60
                var root = madeUpNode("", depth: 0, &budget, &random)
                if random.chance(2) {
                    let cpu = node("cpu@0", [strings("device_type", "cpu"), cells("reg", 0)],
                                   [madeUpNode("x", depth: 3, &budget, &random)])
                    root.children.insert(node("cpus", [cells("#address-cells", 1)], [cpu]), at: 0)
                }
                firmware.deviceTree = blob(root)
                if random.chance(4) { damage(&firmware.deviceTree!, &random) }
            } else {
                var tree = random.one(trees)
                damage(&tree, &random)
                // Often enough the header is left right, so that the damage is reached.
                if tree.count >= 40, random.chance(2) { tree.replaceSubrange(0..<8, with: big(0xd00d_feed) + big(UInt32(tree.count))) }
                firmware.deviceTree = tree
            }
        }
        if firmware.isa != .riscv64, firmware.deviceTree == nil || random.chance(4) {
            var pieces = random.one(tables)
            if random.chance(3) {
                pieces = acpiPieces([madeUpMadt(&random)] + pieces.dropFirst(2).map(\.bytes)
                    .filter { !$0.starts(with: Array("APIC".utf8)) })
            }
            for _ in 0..<1 + random.below(3) {
                // The root pointer and the XSDT seldom: with them damaged nothing else is read.
                let index = random.chance(10) ? random.below(min(2, pieces.count)) : 2 + random.below(max(1, pieces.count - 2))
                if index < pieces.count { damage(&pieces[index].bytes, &random) }
            }
            if !random.chance(20) { fixChecksums(&pieces) }
            firmware.acpi = pieces
        }
        return firmware
    }
}

/// Runs one case and checks what must hold of any graph. True when there was one.
private func run(_ firmware: Firmware, _ label: Comment) -> Bool {
    let host = Host()
    var isResolved = false
    Host.$current.withValue(host) {
        if let tree = firmware.deviceTree {
            tree.withUnsafeBytes { bytes in
                let blob = RawSpan(_unsafeBytes: bytes)
                _ = DeviceTree.size(ofHeader: blob)
                var regions = 0
                do throws(Errno) {
                    try DeviceTree.reservedMemory(in: blob) { range, _ in
                        regions += 1
                        #expect(!range.base.rawValue.addingReportingOverflow(range.size).overflow, label)
                    }
                } catch {}
                #expect(regions <= 2 * bytes.count, label)
            }
        }
        do {
            try resolved(firmware) { machine in
                isResolved = true
                check(machine, label)
            }
        } catch let error as Errno {
            #expect(error == .ENXIO, label)
        } catch {
            Issue.record(error, label)
        }
    }
    #expect(host.liveAllocations == 0, label)
    return isResolved
}

private func check(_ machine: borrowing Resolved, _ label: Comment) {
    let count = machine.graph.count
    #expect(count <= Limits.blocks && machine.order.count == count, label)
    var place = [Int](repeating: -1, count: count)
    for index in 0..<machine.order.count { place[machine.order.block(index).place] = index }
    #expect(!place.contains(-1), label)
    var isSound = true
    for source in 0..<count {
        let id = BlockId(UInt16(source))
        let edges = machine.graph.edges(of: id)
        for index in 0..<edges.count {
            let edge = edges[index]
            if edge.to.place >= count { isSound = false; continue }
            // A wrong block is never begun, and only such a one may be before what it needs.
            if !machine.graph.block(id).isWrong, machine.graph.mustStartFirst(edge, from: id),
               place[edge.to.place] >= place[source] { isSound = false }
        }
        let ranges = machine.graph.ranges(of: id)
        for index in 0..<ranges.count {
            if case .memory(let memory) = ranges[index].range {
                isSound = isSound && !memory.base.rawValue.addingReportingOverflow(memory.size).overflow
            }
        }
    }
    #expect(isSound, label)
    var lines = 0
    machine.report { line in
        lines += 1
        _ = text(line)
    }
    #expect(lines > 0, label)
    for index in 0..<machine.order.count {
        let block = machine.order.block(index)
        if machine.states.begin(block, in: machine.graph) == .starting { machine.states.started(block) }
    }
}

/// Ends the tests when one case takes this long: it would not end.
private final class Watchdog: @unchecked Sendable {
    private let lock = NSLock()
    private var deadline = Date.distantFuture
    private var label = ""

    init() {
        Thread.detachNewThread { [self] in
            while true {
                Thread.sleep(forTimeInterval: 1)
                lock.lock()
                let (late, label) = (Date() > deadline, label)
                lock.unlock()
                if late {
                    say("fuzz: \(label) does not end")
                    abort()
                }
            }
        }
    }
    func watch(_ label: String, seconds: TimeInterval) {
        lock.lock()
        (self.label, deadline) = (label, seconds.isFinite ? Date() + seconds : .distantFuture)
        lock.unlock()
    }
}

@Suite struct Fuzzer {
    @Test func hostileDescriptions() throws {
        let environment = ProcessInfo.processInfo.environment
        let duration = environment["KANE_FUZZ_SECONDS"].flatMap(Double.init) ?? 3
        let seed = environment["KANE_FUZZ_SEED"].flatMap { UInt64($0) } ?? UInt64(Date().timeIntervalSince1970 * 1000)
        let only = environment["KANE_FUZZ_CASE"].flatMap { UInt64($0) }
        let isTraced = environment["KANE_FUZZ_TRACE"] != nil
        say("fuzz: KANE_FUZZ_SEED=\(seed), \(duration) s")

        let seeds = try Seeds()
        let watchdog = Watchdog()
        let start = Date()
        var number: UInt64 = only ?? 0
        var resolvedCases = 0
        var slowest = 0.0
        repeat {
            // Each case from a seed of its own, so that it runs alone as it ran.
            var random = Random(state: seed &+ number &* 0x2545_f491_4f6c_dd1d)
            let label = "KANE_FUZZ_SEED=\(seed) KANE_FUZZ_CASE=\(number)"
            if isTraced { say("fuzz: \(label)") }
            watchdog.watch(label, seconds: 60)
            let firmware = seeds.make(&random)
            let before = Date()
            if run(firmware, "\(label)") { resolvedCases += 1 }
            let took = Date().timeIntervalSince(before)
            slowest = max(slowest, took)
            #expect(took < 10, "\(label)")
            number += 1
        } while only == nil && Date().timeIntervalSince(start) < duration
        watchdog.watch("", seconds: .infinity)
        say("fuzz: \(only == nil ? number : 1) cases, \(resolvedCases) gave a graph, slowest \(Int(slowest * 1000)) ms")
    }
}
