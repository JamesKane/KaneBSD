// SPDX-License-Identifier: BSD-2-Clause
// One small tree for each rule of the devicetree, and for each fault.
import Testing
@testable import KernelFoundation
@testable import Machine

private func all(_ features: RiscvFeatures...) -> RiscvFeatures { features.reduce(.none) { $0 | $1 } }

private func riscv(_ tree: [UInt8]) -> Firmware { Firmware(isa: .riscv64, deviceTree: tree) }

extension Resolved {
    borrowing func id(_ name: StaticString) -> BlockId { graph.block(named: name)! }
    borrowing func block(_ name: StaticString) -> Block { graph.block(id(name)) }
    borrowing func memory(_ name: StaticString) -> [UInt64] {
        let ranges = graph.ranges(of: id(name))
        var bases: [UInt64] = []
        for index in 0..<ranges.count { if case .memory(let memory) = ranges[index].range { bases.append(memory.base.rawValue) } }
        return bases
    }
    /// The interrupts of a block: the target's name and the number.
    borrowing func interrupts(_ name: StaticString) -> [String] {
        let edges = graph.edges(of: id(name))
        var result: [String] = []
        for index in 0..<edges.count {
            guard case .interrupt(let spec) = edges[index].kind else { continue }
            let target = graph.name(graph.block(edges[index].to).name)
            let text = String(decoding: (0..<Int(target.count)).map { target.bytes[$0] }, as: UTF8.self)
            result.append("\(text) \(spec.number == .max ? "-1" : String(spec.number))")
        }
        return result
    }
    borrowing func faultKinds() -> [FaultKind] { (0..<faults.count).map { faults[$0].kind } }
    borrowing func isFaulted(_ kind: FaultKind, on name: StaticString) -> Bool {
        let block = id(name)
        return (0..<faults.count).contains { faults[$0].kind == kind && faults[$0].block == block }
    }
}

private func bus(_ name: String, _ properties: [Property], _ children: [TreeNode]) -> TreeNode {
    node(name, [strings("compatible", "simple-bus")] + properties, children)
}

@Suite struct Trees {
    @Test func theSmallMachineHasNoFault() throws {
        try resolved(riscv(riscvTree())) {
            let faults = $0.faultKinds()
            #expect(faults == [])
            let contexts = $0.interrupts("plic@c000000")
            #expect(contexts == ["interrupt-controller 11", "interrupt-controller 9"])
        }
    }

    @Test func disabledNodesAreKept() throws {
        let tree = riscvTree(soc: [
            bus("off@0", [strings("status", "disabled"), flag("ranges"), cells("#address-cells", 2), cells("#size-cells", 2)],
                [uart("serial@1000", at: 0x1000, [strings("status", "okay")])]),
            uart("serial@2000", at: 0x2000, [strings("status", "reserved")]),
            uart("serial@3000", at: 0x3000, [strings("status", "ok")]),
        ])
        try resolved(riscv(tree)) {
            var disabled: [Bool] = []
            for name in ["off@0", "serial@1000", "serial@2000", "serial@3000"] as [StaticString] {
                disabled.append($0.block(name).isDisabled)
            }
            #expect(disabled == [true, true, true, false])
            let state = $0.states.state(of: $0.id("serial@2000"))
            #expect(state == .disabled)
        }
    }

    @Test func rangesTranslate() throws {
        // Two buses with one cell each, moved by their ranges, one with an empty one below.
        let inner = bus("inner@10000", [cells("#address-cells", 1), cells("#size-cells", 1),
                                        cells("ranges", 0, 0x1_0000, 0x1_0000)], [
            bus("same", [cells("#address-cells", 1), cells("#size-cells", 1), flag("ranges")], [
                node("dev@20", [strings("compatible", "x"), cells("reg", 0x20, 4, 0x40, 4),
                                strings("reg-names", "first", "second")]),
            ]),
        ])
        let outer = bus("outer@40000000", [cells("#address-cells", 1), cells("#size-cells", 1),
                                           cells("ranges", 0, 0, 0x4000_0000, 0x10_0000)], [inner])
        // No ranges: an address on I²C, say, and no memory.
        let i2c = node("i2c@50000", [strings("compatible", "x"), cells("reg", 0, 0x50000, 0, 0x100),
                                     cells("#address-cells", 1), cells("#size-cells", 0)],
                       [node("chip@1a", [strings("compatible", "x"), cells("reg", 0x1a)])])
        let window = node("window", [strings("compatible", "x"), cells("#address-cells", 1), cells("#size-cells", 1)],
                          [node("behind@8", [strings("compatible", "x"), cells("reg", 8, 4)])])
        try resolved(riscv(riscvTree(soc: [outer, i2c, window]))) {
            let device = $0.memory("dev@20")
            #expect(device == [0x4001_0020, 0x4001_0040])
            let chip = $0.memory("chip@1a")
            #expect(chip == [])
            let behind = $0.memory("behind@8")
            #expect(behind == [])
            let faults = $0.faultKinds()
            #expect(faults == [])
            let ranges = $0.graph.ranges(of: $0.id("dev@20"))
            let second = $0.graph.name(ranges[1].name).matches("second")
            #expect(second)
        }
    }

    @Test func pciSpaceIsMatched() throws {
        // Three cells: the first says whether it is memory or ports.
        let pci = bus("pci", [cells("#address-cells", 3), cells("#size-cells", 2),
                              list("ranges", [0x0100_0000, 0, 0, 0, 0x300_0000, 0, 0x10000,
                                              0x0200_0000, 0, 0, 0, 0x4000_0000, 0, 0x10000])],
                      [node("card", [strings("compatible", "x"), cells("reg", 0x0200_0000, 0, 0x100, 0, 0x10)])])
        try resolved(riscv(riscvTree(soc: [pci]))) {
            let card = $0.memory("card")
            #expect(card == [0x4000_0100])
        }
    }

    @Test func registersThatCannotBeRead() throws {
        func soc(_ name: String, _ properties: [Property], _ child: [Property]) -> TreeNode {
            bus(name, properties, [node("in-" + name, [strings("compatible", "x")] + child)])
        }
        let tree = riscvTree(soc: [
            soc("cells", [cells("#address-cells", 5), cells("#size-cells", 1), flag("ranges")], [cells("reg", 0, 0)]),
            soc("short", [cells("#address-cells", 2), cells("#size-cells", 2), flag("ranges")], [cells("reg", 0, 1, 2)]),
            soc("outside", [cells("#address-cells", 1), cells("#size-cells", 1), cells("ranges", 0, 0, 0x1000, 0x100)],
                [cells("reg", 0x200, 4)]),
            soc("overflow", [cells("#address-cells", 1), cells("#size-cells", 1),
                             cells("ranges", 0, 0xffff_ffff, 0xffff_ffff, 0x1000)], [cells("reg", 0x800, 4)]),
            soc("wide", [cells("#address-cells", 4), cells("#size-cells", 2), flag("ranges")],
                [cells("reg", 1, 0, 0, 0, 0, 4)]),
            soc("sum", [cells("#address-cells", 2), cells("#size-cells", 2), flag("ranges")],
                [cells("reg", 0xffff_ffff, 0xffff_fff0, 0, 0x100)]),
        ])
        try resolved(riscv(tree)) {
            for name in ["in-cells", "in-short", "in-outside", "in-overflow", "in-wide", "in-sum"] as [StaticString] {
                let isWrong = $0.block(name).isWrong
                let state = $0.states.state(of: $0.id(name))
                #expect(isWrong && state == .wrong, "\(name)")
            }
            let kinds = $0.faultKinds()
            #expect(kinds == Array(repeating: FaultKind.badRegister, count: 6))
        }
    }

    @Test func interruptParentsAreInherited() throws {
        // A controller with no phandle that names it, found as the node's ancestor.
        let expander = node("expander@0", [strings("compatible", "x"), flag("interrupt-controller"),
                                           cells("#interrupt-cells", 1), cells("#address-cells", 1), cells("#size-cells", 0)],
                            [node("key", [strings("compatible", "x"), cells("interrupts", 4)])])
        let nested = bus("nested", [flag("ranges"), cells("#address-cells", 2), cells("#size-cells", 2)],
                         [uart("serial@1000", at: 0x1000), expander])
        // The second names parents of its own, with `interrupts-extended`.
        let tree = riscvTree(soc: [nested, node("direct", [strings("compatible", "x"), cells("interrupts-extended", 2, 7, 1, 5),
                                                      cells("interrupts", 99)])])
        try resolved(riscv(tree)) {
            let serial = $0.interrupts("serial@1000")
            #expect(serial == ["plic@c000000 10"])
            let key = $0.interrupts("key")
            // `interrupt-parent` of the bus above counts before the ancestor that is a controller.
            #expect(key == ["plic@c000000 4"])
            let direct = $0.interrupts("direct")
            #expect(direct == ["plic@c000000 7", "interrupt-controller 5"])
        }
        let alone = blob(node("", [cells("#address-cells", 2), cells("#size-cells", 2)], [
            node("expander", [strings("compatible", "x"), flag("interrupt-controller"), cells("#interrupt-cells", 1)],
                 [node("key", [strings("compatible", "x"), cells("interrupts", 4)])]),
        ]))
        try resolved(Firmware(isa: .arm64, deviceTree: alone)) {
            let key = $0.interrupts("key")
            #expect(key == ["expander -1"])
        }
    }

    private func arm(_ soc: [TreeNode]) -> [UInt8] {
        let gic = node("intc@8000000", [strings("compatible", "arm,gic-v3"), cells("#interrupt-cells", 3),
                                        flag("interrupt-controller"), cells("reg", 0, 0x800_0000, 0, 0x1_0000),
                                        cells("interrupts", 1, 9, 4), cells("phandle", 1)])
        let timer = node("timer", [strings("compatible", "arm,armv8-timer"), cells("interrupts", 1, 13, 4, 1, 14, 4),
                                   cells("clock-frequency", 24_000_000)])
        let cpu = node("cpu@0", [strings("device_type", "cpu"), cells("reg", 0), strings("enable-method", "psci")])
        return blob(node("", [cells("#address-cells", 2), cells("#size-cells", 2), cells("interrupt-parent", 1),
                              strings("compatible", "test,arm")], [
            node("cpus", [cells("#address-cells", 1), cells("#size-cells", 0)], [cpu]),
            node("psci", [strings("compatible", "arm,psci-1.0"), strings("method", "smc")]), gic, timer,
        ] + soc))
    }

    @Test func aGicThatNamesItselfIsNoCycle() throws {
        try resolved(Firmware(isa: .arm64, deviceTree: arm([]))) {
            let faults = $0.faultKinds()
            #expect(faults == [])
            let own = $0.interrupts("intc@8000000")
            #expect(own == ["intc@8000000 25"])
            let gic = $0.id("intc@8000000")
            let state = $0.states.begin(gic, in: $0.graph)
            #expect(state == .starting)
            let timer = $0.interrupts("timer")
            #expect(timer == ["intc@8000000 29", "intc@8000000 30"])
            let clock = $0.graph.clocks.armTimer
            #expect(clock == 24_000_000)
        }
    }

    @Test func gicCells() throws {
        func device(_ name: String, _ a: UInt32, _ b: UInt32, _ c: UInt32) -> TreeNode {
            node(name, [strings("compatible", "x"), cells("interrupts", a, b, c)])
        }
        try resolved(Firmware(isa: .arm64, deviceTree: arm([
            device("spi", 0, 5, 1), device("ppi", 1, 5, 2), device("espi", 2, 5, 4), device("eppi", 3, 5, 8),
            device("kind", 4, 5, 4), device("number", 0, 0xffff_fff0, 4),
        ]))) {
            var lines: [String] = []
            for name in ["spi", "ppi", "espi", "eppi"] as [StaticString] { lines += $0.interrupts(name) }
            #expect(lines == ["intc@8000000 37", "intc@8000000 21", "intc@8000000 4101", "intc@8000000 1061"])
            let kind = $0.isFaulted(.badInterrupt, on: "kind")
            let number = $0.isFaulted(.badInterrupt, on: "number")
            #expect(kind && number)
        }
    }

    @Test func interruptsThatCannotBeRead() throws {
        func controller(_ name: String, _ phandle: UInt32, _ properties: [Property]) -> TreeNode {
            node(name, [strings("compatible", "x"), flag("interrupt-controller"), cells("phandle", phandle)] + properties)
        }
        func device(_ name: String, _ properties: [Property]) -> TreeNode {
            node(name, [strings("compatible", "x")] + properties)
        }
        let tree = riscvTree(soc: [
            controller("none", 10, []), controller("zero", 11, [cells("#interrupt-cells", 0)]),
            controller("five", 12, [cells("#interrupt-cells", 5)]), controller("two", 13, [cells("#interrupt-cells", 2)]),
            device("a", [cells("interrupt-parent", 10), cells("interrupts", 1)]),
            device("b", [cells("interrupt-parent", 11), cells("interrupts", 1)]),
            device("c", [cells("interrupt-parent", 12), cells("interrupts", 1, 2, 3, 4, 5)]),
            device("d", [cells("interrupt-parent", 13), cells("interrupts", 1, 2, 3)]),
            device("e", [cells("interrupt-parent", 99), cells("interrupts", 1)]),
            device("f", [cells("interrupts-extended", 99, 1)]),
            device("g", [cells("msi-parent", 99)]),
        ])
        try resolved(riscv(tree)) {
            var wrong: [Bool] = []
            for name in ["a", "b", "c", "d", "e", "f", "g"] as [StaticString] { wrong.append($0.block(name).isWrong) }
            #expect(wrong == Array(repeating: true, count: 7))
            for name in ["e", "f", "g"] as [StaticString] {
                let dangling = $0.isFaulted(.danglingReference, on: name)
                #expect(dangling, "\(name)")
            }
        }
    }

    @Test func aPlicWithADisabledHartStarts() throws {
        // As the riscv boards are: a hart that is off, with its place among the contexts.
        let off = node("cpu@1", [strings("device_type", "cpu"), strings("compatible", "riscv"), cells("reg", 1),
                                 strings("status", "disabled")],
                       [node("interrupt-controller", [strings("compatible", "riscv,cpu-intc"), cells("#interrupt-cells", 1),
                                                      flag("interrupt-controller"), cells("phandle", 3)])])
        let tree = node("", [cells("#address-cells", 2), cells("#size-cells", 2)], [
            node("cpus", [cells("#address-cells", 1), cells("#size-cells", 0)], [
                node("cpu@0", [strings("device_type", "cpu"), strings("compatible", "riscv"), cells("reg", 0),
                               strings("mmu-type", "riscv,sv39")],
                     [node("intc0", [strings("compatible", "riscv,cpu-intc"), cells("#interrupt-cells", 1),
                                     flag("interrupt-controller"), cells("phandle", 1)])]),
                off,
            ]),
            node("plic", [strings("compatible", "sifive,plic-1.0.0"), cells("#interrupt-cells", 1),
                          flag("interrupt-controller"), cells("interrupts-extended", 1, 0xffff_ffff, 1, 9, 3, 0xffff_ffff, 3, 9)]),
        ])
        try resolved(riscv(blob(tree))) {
            let faults = $0.faultKinds()
            #expect(faults == [])
            let contexts = $0.interrupts("plic")
            #expect(contexts == ["intc0 -1", "intc0 9", "interrupt-controller -1", "interrupt-controller 9"])
            // Entry 3 keeps its place.
            let edges = $0.graph.edges(of: $0.id("plic"))
            let last = edges[edges.count - 1].index
            #expect(last == 3)
            $0.states.started($0.id("intc0"))
            let plic = $0.states.begin($0.id("plic"), in: $0.graph)
            #expect(plic == .starting)
        }
    }

    @Test func aPhandleTwice() throws {
        let tree = riscvTree(soc: [
            node("second", [strings("compatible", "x"), flag("interrupt-controller"), cells("#interrupt-cells", 1),
                            cells("phandle", 2)]),
            uart("serial@1000", at: 0x1000),
        ])
        try resolved(riscv(tree)) {
            let kinds = $0.faultKinds()
            #expect(kinds == [.duplicatePhandle])
            // The first counts.
            let serial = $0.interrupts("serial@1000")
            #expect(serial == ["plic@c000000 10"])
        }
    }

    @Test func aCycle() throws {
        func controller(_ name: String, _ phandle: UInt32, parent: UInt32) -> TreeNode {
            node(name, [strings("compatible", "arm,gic-v3"), flag("interrupt-controller"), cells("#interrupt-cells", 3),
                        cells("phandle", phandle), cells("interrupt-parent", parent), cells("interrupts", 0, 1, 4)])
        }
        let tree = riscvTree(soc: [controller("one", 10, parent: 11), controller("two", 11, parent: 12),
                                   controller("three", 12, parent: 10),
                                   node("after", [strings("compatible", "x"), cells("interrupts-extended", 10, 0, 2, 4)])])
        try resolved(riscv(tree)) {
            let kinds = $0.faultKinds()
            #expect(kinds == [.cycle, .cycle, .cycle])
            let states = [$0.states.state(of: $0.id("one")), $0.states.state(of: $0.id("two")),
                          $0.states.state(of: $0.id("three")), $0.states.state(of: $0.id("after"))]
            #expect(states == [.wrong, .wrong, .wrong, .described])
            let after = $0.states.begin($0.id("after"), in: $0.graph)
            #expect(after == .waiting(on: $0.id("one")))
        }
    }

    @Test func overlaps() throws {
        let parent = node("parent@1000", [strings("compatible", "simple-mfd"), cells("reg", 0, 0x1000, 0, 0x1000),
                                          cells("#address-cells", 2), cells("#size-cells", 2), flag("ranges")],
                          [node("child@1100", [strings("compatible", "x"), cells("reg", 0, 0x1100, 0, 0x10)])])
        let tree = riscvTree(soc: [
            parent,
            node("a@3000", [strings("compatible", "x"), cells("reg", 0, 0x3000, 0, 0x100)]),
            node("b@30ff", [strings("compatible", "x"), cells("reg", 0, 0x30ff, 0, 0x100)]),
            node("off@3000", [strings("compatible", "x"), cells("reg", 0, 0x3000, 0, 0x100), strings("status", "disabled")]),
            node("touching@31ff", [strings("compatible", "x"), cells("reg", 0, 0x31ff, 0, 1)]),
        ])
        try resolved(riscv(tree)) {
            let kinds = $0.faultKinds()
            #expect(kinds == [.overlap])
            let pair = ($0.faults[0].block, $0.faults[0].other)
            let expected = ($0.id("a@3000"), $0.id("b@30ff"))
            #expect(pair.0 == expected.0 && pair.1 == expected.1)
            let state = $0.states.state(of: $0.id("a@3000"))
            #expect(state == .described)
        }
    }

    @Test func manyOverlapsAreBounded() throws {
        let same = (0..<600).map { node("n\($0)", [strings("compatible", "x"), cells("reg", 0, 0x1000, 0, 0x100)]) }
        try resolved(riscv(riscvTree(soc: same))) {
            let count = $0.faults.count
            #expect(count == 65)
            let limit = $0.faults.contains(.limit)
            #expect(limit)
        }
    }

    @Test func theLimits() throws {
        let blocks = (0..<5000).map { node("n\($0)", [strings("compatible", "x")]) }
        try resolved(riscv(riscvTree(soc: blocks))) {
            let count = $0.graph.count
            #expect(count == 4096)
            let kinds = $0.faultKinds()
            // The limit, once. The SBI's blocks come last and are not there, so the CPU names no block.
            #expect(kinds == [.limit, .danglingReference, .noTimer])
        }
        let edges = (0..<20).map {
            node("n\($0)", [strings("compatible", "x"), list("interrupts-extended", Array(repeating: [2, 1], count: 1000).flatMap { $0 })])
        }
        try resolved(riscv(riscvTree(soc: edges))) {
            var total = 0
            for place in 0..<$0.graph.count { total += $0.graph.edges(of: BlockId(UInt16(place))).count }
            #expect(total == 16384)
            let limit = $0.faults.contains(.limit)
            #expect(limit)
        }
        let ranges = node("many", [strings("compatible", "x"),
                                   list("reg", (0..<300).flatMap { [0, UInt32($0) * 0x10, 0, 4] })])
        try resolved(riscv(riscvTree(soc: [ranges]))) {
            let count = $0.graph.ranges(of: $0.id("many")).count
            #expect(count == 255)
            let limit = $0.faults.contains(.limit)
            #expect(limit)
        }
        // More faults than are kept.
        let wrong = (0..<400).map { node("n\($0)", [strings("compatible", "x"), cells("interrupts-extended", 99)]) }
        try resolved(riscv(riscvTree(soc: wrong))) {
            let count = $0.faults.count
            let dropped = $0.faults.dropped
            #expect(count == 256 && dropped == 144)
        }
    }

    @Test func treesThatAreRefused() throws {
        func refused(_ bytes: [UInt8], _ comment: Comment) {
            #expect(throws: Errno.ENXIO, comment) { _ = try report(riscv(bytes)) }
        }
        let good = riscvTree()
        func changed(_ offset: Int, _ value: UInt32) -> [UInt8] {
            var tree = good
            tree.replaceSubrange(offset..<offset + 4, with: big(value))
            return tree
        }
        refused([], "nothing")
        refused(Array(good.prefix(39)), "no header")
        refused(changed(0, 0), "magic")
        refused(changed(4, UInt32(good.count + 1)), "longer than the bytes")
        refused(changed(4, 3 << 20), "too large")
        refused(changed(8, UInt32(good.count)), "structure outside")
        refused(changed(12, 0xffff_fff0), "strings outside")
        refused(changed(16, UInt32(good.count)), "reservations outside")
        refused(changed(20, 15), "old version")
        refused(changed(24, 18), "new version")
        refused(changed(36, 8), "no end")
        var deep = node("x")
        for _ in 0..<30 { deep = node("x", [], [deep]) }
        #expect(throws: Never.self) { _ = try report(Firmware(isa: .arm64, deviceTree: blob(node("", [], [node("y")])))) }
        refused(blob(node("", [], [node("x", [], [deep])])), "33 deep")
        #expect(throws: Never.self) { _ = try report(riscv(blob(node("", [], [deep])))) }
        // Version 16 has no size of the structure.
        #expect(throws: Never.self) { _ = try report(riscv(changed(20, 16))) }
    }

    @Test func riscvFeatures() throws {
        func features(_ property: Property) throws -> RiscvFeatures {
            let cpu = node("cpu@0", [strings("device_type", "cpu"), cells("reg", 0), property])
            let tree = blob(node("", [], [node("cpus", [cells("#address-cells", 1)], [cpu])]))
            return try resolved(riscv(tree)) {
                guard case .cpu(let cpu) = $0.block("cpu@0").kind else { return .none }
                return cpu.features
            }
        }
        let old = try features(strings("riscv,isa", "rv64imafdc_zicbom_sstc_zunknown_svpbmt"))
        #expect(old == all(.i, .m, .a, .f, .d, .c, .zicbom, .sstc, .svpbmt))
        let general = try features(strings("riscv,isa", "rv64gcvzba_zbb"))
        #expect(general == all(.i, .m, .a, .f, .d, .zicsr, .zifencei, .c, .v, .zba, .zbb))
        let listed = try features(strings("riscv,isa-extensions", "i", "m", "zbs", "sstc"))
        #expect(listed == all(.i, .m, .zbs, .sstc))
        let none = try features(strings("riscv,isa", "x86"))
        #expect(none == .none)
    }

    @Test func startableHarts() throws {
        func hart(_ id: UInt32, _ properties: [Property]) -> TreeNode {
            node("cpu@\(id)", [strings("device_type", "cpu"), cells("reg", id)] + properties)
        }
        let tree = blob(node("", [], [node("cpus", [cells("#address-cells", 1)], [
            hart(0, [strings("mmu-type", "riscv,sv39")]), hart(1, []), hart(2, [strings("mmu-type", "riscv,none")]),
            hart(3, [strings("mmu-type", "riscv,sv39"), strings("status", "disabled")]),
        ])]))
        try resolved(Firmware(isa: .riscv64, bootCpu: 0, deviceTree: tree)) {
            var startable: [Bool] = []
            let cpus = $0.graph.cpus()
            for index in 0..<cpus.count {
                if case .cpu(let cpu) = $0.graph.block(cpus[index]).kind { startable.append(cpu.canStart) }
            }
            #expect(startable == [true, false, false, false])
        }
    }

    @Test func theBootCpuIsFirst() throws {
        let tree = blob(node("", [], [node("cpus", [cells("#address-cells", 2)], [
            node("cpu@0", [strings("device_type", "cpu"), cells("reg", 0, 0)]),
            node("cpu@100", [strings("device_type", "cpu"), cells("reg", 0, 0x100)]),
            node("cpu@100000000", [strings("device_type", "cpu"), cells("reg", 1, 0)]),
        ])]))
        // Of MPIDR only the affinity counts.
        try resolved(Firmware(isa: .arm64, bootCpu: 0x1_0000_0000, deviceTree: tree)) {
            let first = $0.graph.cpus()[0]
            let id = $0.id("cpu@100000000")
            #expect(first == id)
        }
        try resolved(Firmware(isa: .arm64, bootCpu: 7, deviceTree: tree)) {
            let kinds = $0.faultKinds()
            #expect(kinds == [.bootCpuMissing, .noInterruptController, .noTimer])
            let fatal = $0.faults.isFatal
            #expect(fatal)
        }
    }

    @Test func theSameCpuTwice() throws {
        let cpu = { (name: String, phandle: UInt32) in
            node(name, [strings("device_type", "cpu"), strings("compatible", "riscv"), cells("reg", 0),
                        strings("mmu-type", "riscv,sv39")],
                 [node("intc-" + name, [strings("compatible", "riscv,cpu-intc"), cells("#interrupt-cells", 1),
                                        flag("interrupt-controller"), cells("phandle", phandle)])])
        }
        let twice = blob(node("", [], [node("cpus", [cells("#address-cells", 1)], [cpu("one", 1), cpu("two", 2)]),
                                       node("plic", [strings("compatible", "riscv,plic0"), cells("#interrupt-cells", 1),
                                                     flag("interrupt-controller"), cells("interrupts-extended", 1, 9, 2, 9)])]))
        // Neither is a `cpu@`, so their device_type makes them CPUs.
        try resolved(riscv(twice)) {
            let kinds = $0.faultKinds()
            #expect(kinds == [.duplicateCpu])
            let cpus = $0.graph.cpus().count
            #expect(cpus == 1)
            let none = $0.graph.block(named: "two") == nil
            #expect(none)
            // What was under the second is under the first.
            let parent = $0.graph.parent(of: $0.id("intc-two"))
            let first = $0.id("one")
            #expect(parent == first)
        }
    }

    @Test func theConsole() throws {
        func tree(_ path: String, aliases: Bool = true) -> [UInt8] {
            riscvTree([node("chosen", [strings("stdout-path", path)])]
                      + (aliases ? [node("aliases", [strings("serial0", "/soc/serial@2000")])] : []),
                      soc: [uart("serial@1000", at: 0x1000), uart("serial@2000", at: 0x2000, [cells("reg-shift", 2),
                                                                                             cells("reg-io-width", 4)])])
        }
        func console(_ firmware: Firmware) throws -> String {
            try resolved(firmware) { machine in
                guard let id = machine.graph.console else { return machine.faultKinds() == [] ? "none" : "fault" }
                let name = machine.graph.name(machine.graph.block(id).name)
                return String(decoding: (0..<Int(name.count)).map { name.bytes[$0] }, as: UTF8.self)
            }
        }
        #expect(try console(riscv(tree("serial0:115200n8"))) == "serial@2000")
        #expect(try console(riscv(tree("/soc/serial@1000"))) == "serial@1000")
        // Without the unit address, the first of the name.
        #expect(try console(riscv(tree("/soc/serial"))) == "serial@1000")
        #expect(try console(riscv(tree("serial1"))) == "fault")
        #expect(try console(riscv(tree("/soc/no"))) == "fault")
        #expect(try console(riscv(riscvTree())) == "none")
        // The loader's setting counts before the tree.
        var firmware = riscv(tree("serial0"))
        firmware.console = "mm:0x1000,br:115200"
        #expect(try console(firmware) == "serial@1000")
        firmware.console = "dt:pl011,mm:0x9000000,br:115200"
        #expect(try console(firmware) == "console")
        try resolved(firmware) {
            let kind = $0.block("console").kind
            #expect(kind == .uart(.pl011))
            let bases = $0.memory("console")
            #expect(bases == [0x900_0000])
        }
        for bad in ["br:115200", "mm:zz", "mm:0xfffffffffffffff8", "io:0x10000", "mm:", "pv:1,pd:2"] {
            firmware.console = bad
            try resolved(firmware) {
                let kinds = $0.faultKinds()
                #expect(kinds == [.badConsole], "\(bad) \(kinds)")
                let console = $0.graph.console
                #expect(console == $0.id("serial@2000"), "\(bad)")
            }
        }
        firmware.console = "mm:0x2000,rs:2,rw:4,xo=0"
        #expect(try console(firmware) == "serial@2000")
        try resolved(riscv(tree("serial0"))) {
            let kind = $0.block("serial@2000").kind
            #expect(kind == .uart(.ns16550(stride: 4, width: 4)))
        }
    }

    @Test func reservedMemory() throws {
        let region = { (name: String, base: UInt32, extra: [Property]) in
            node(name, [cells("reg", 0, base, 0, 0x1000)] + extra)
        }
        let tree = blob(node("", [cells("#address-cells", 2), cells("#size-cells", 1),
                                  cells("memreserve", 0, 0x5000, 0x100, 0, 0x6000, 0)], [
            node("reserved-memory", [cells("#address-cells", 2), cells("#size-cells", 2), flag("ranges")], [
                region("firmware@10000", 0x10000, [flag("no-map")]),
                region("shared@20000", 0x20000, []),
                region("off@30000", 0x30000, [strings("status", "disabled")]),
                node("request", [cells("size", 0, 0x1000)]),
                node("two", [cells("reg", 0, 0x40000, 0, 0x10, 0, 0x50000, 0, 0x10)]),
            ]),
            node("other", [], [region("not@1", 1, [])]),
        ]), reservations: [(0x1000, 0x100), (0x2000, 0), (.max, 2), (.max - 0xfff, 0x1000), (0x3000, 0x100)])
        var regions: [String] = []
        try tree.withUnsafeBytes { bytes in
            try DeviceTree.reservedMemory(in: RawSpan(_unsafeBytes: bytes)) { range, isUnmapped in
                regions.append("\(String(range.base.rawValue, radix: 16))+\(range.size)\(isUnmapped ? " no-map" : "")")
            }
        }
        #expect(regions == ["1000+256", "3000+256", "10000+4096 no-map", "20000+4096", "40000+16", "50000+16", "5000+256"])
        var refusal: Errno?
        [UInt8](repeating: 0, count: 64).withUnsafeBytes { bytes in
            do throws(Errno) {
                try DeviceTree.reservedMemory(in: RawSpan(_unsafeBytes: bytes)) { _, _ in }
            } catch {
                refusal = error
            }
        }
        #expect(refusal == .EINVAL)
        let size = tree.withUnsafeBytes { DeviceTree.size(ofHeader: RawSpan(_unsafeBytes: $0).extracting(first: 8)) }
        #expect(size == tree.count)
    }

    @Test func corrections() throws {
        let tree = riscvTree(soc: [uart("serial@1000", at: 0x1000), uart("serial@2000", at: 0x2000)],
                             root: [strings("compatible", "test,board", "test,other")])
        let table = [
            CorrectionEntry(machine: .deviceTree("test,board"), correction: .disable(block: "serial@1000"), why: "broken"),
            CorrectionEntry(machine: .deviceTree("test,board"),
                            correction: .replaceInterrupt(block: "serial@2000", index: 0, number: 33, trigger: .levelLow),
                            why: "wrong line"),
            CorrectionEntry(machine: .deviceTree("another"), correction: .disable(block: "serial@2000"), why: "not ours"),
        ]
        let host = Host()
        try Host.$current.withValue(host) { try resolved(riscv(tree), corrections: table) {
            let state = $0.states.state(of: $0.id("serial@1000"))
            #expect(state == .disabled)
            let lines = $0.interrupts("serial@2000")
            #expect(lines == ["plic@c000000 33"])
            let other = $0.states.state(of: $0.id("serial@2000"))
            #expect(other == .described)
        } }
        let logged = host.lines.filter { $0.hasPrefix("machine: corrected") }
        #expect(logged == ["machine: corrected: broken\n", "machine: corrected: wrong line\n"])
    }
}
