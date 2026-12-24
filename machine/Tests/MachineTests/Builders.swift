// SPDX-License-Identifier: BSD-2-Clause
// Small devicetrees and ACPI tables, made for one rule or fault each.

// MARK: Devicetrees

struct Property {
    var name: String
    var value: [UInt8]
}

struct TreeNode {
    var name: String
    var properties: [Property]
    var children: [TreeNode]
}

func node(_ name: String, _ properties: [Property] = [], _ children: [TreeNode] = []) -> TreeNode {
    TreeNode(name: name, properties: properties, children: children)
}

func cells(_ name: String, _ values: UInt32...) -> Property {
    Property(name: name, value: values.flatMap(big))
}

func list(_ name: String, _ values: [UInt32]) -> Property { Property(name: name, value: values.flatMap(big)) }

func strings(_ name: String, _ values: String...) -> Property {
    Property(name: name, value: values.flatMap { Array($0.utf8) + [0] })
}

func flag(_ name: String) -> Property { Property(name: name, value: []) }

func big(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) } }
func big64(_ value: UInt64) -> [UInt8] { big(UInt32(value >> 32)) + big(UInt32(truncatingIfNeeded: value)) }

/// The blob, version 17.
func blob(_ root: TreeNode, reservations: [(UInt64, UInt64)] = []) -> [UInt8] {
    var structure: [UInt8] = []
    var table: [UInt8] = []
    var offsets: [String: Int] = [:]
    func pad() { while structure.count % 4 != 0 { structure.append(0) } }
    func write(_ node: TreeNode) {
        structure += big(1) + Array(node.name.utf8) + [0]
        pad()
        for property in node.properties {
            let offset = offsets[property.name] ?? table.count
            if offsets[property.name] == nil {
                offsets[property.name] = offset
                table += Array(property.name.utf8) + [0]
            }
            structure += big(3) + big(UInt32(property.value.count)) + big(UInt32(offset)) + property.value
            pad()
        }
        node.children.forEach(write)
        structure += big(2)
    }
    write(root)
    structure += big(9)
    let reserved = reservations.flatMap { big64($0.0) + big64($0.1) } + [UInt8](repeating: 0, count: 16)
    let structureOffset = 40 + reserved.count
    let stringsOffset = structureOffset + structure.count
    let total = stringsOffset + table.count
    var header: [UInt8] = []
    for value in [0xd00d_feed, total, structureOffset, stringsOffset, 40, 17, 16, 0, table.count, structure.count] {
        header += big(UInt32(value))
    }
    return header + reserved + structure + table
}

/// A riscv64 machine with the least that resolves without a fault: a hart, its interrupt
/// controller, and a PLIC. Phandle 1 is the hart's controller, 2 the PLIC.
func riscvTree(_ extra: [TreeNode] = [], soc: [TreeNode] = [], root: [Property] = [], reservations: [(UInt64, UInt64)] = [])
    -> [UInt8] {
    let cpu = node("cpu@0", [strings("device_type", "cpu"), strings("compatible", "riscv"), cells("reg", 0),
                             strings("mmu-type", "riscv,sv39"), strings("riscv,isa", "rv64imafdc_sstc")], [
        node("interrupt-controller", [strings("compatible", "riscv,cpu-intc"), cells("#interrupt-cells", 1),
                                      flag("interrupt-controller"), cells("phandle", 1)]),
    ])
    let plic = node("plic@c000000", [strings("compatible", "riscv,plic0"), cells("reg", 0, 0xc00_0000, 0, 0x60_0000),
                                     cells("#interrupt-cells", 1), flag("interrupt-controller"),
                                     cells("interrupts-extended", 1, 11, 1, 9), cells("phandle", 2)])
    return blob(node("", [cells("#address-cells", 2), cells("#size-cells", 2)] + root, [
        node("cpus", [cells("#address-cells", 1), cells("#size-cells", 0), cells("timebase-frequency", 1_000_000)], [cpu]),
        node("soc", [strings("compatible", "simple-bus"), cells("#address-cells", 2), cells("#size-cells", 2),
                     flag("ranges"), cells("interrupt-parent", 2)], [plic] + soc),
    ] + extra), reservations: reservations)
}

func uart(_ name: String, at address: UInt32, _ properties: [Property] = []) -> TreeNode {
    node(name, [strings("compatible", "ns16550a"), cells("reg", 0, address, 0, 0x100), cells("interrupts", 10)]
         + properties)
}

// MARK: ACPI

func little(_ value: UInt64, _ count: Int) -> [UInt8] {
    (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
}

func checksum(_ bytes: [UInt8]) -> UInt8 { 0 &- bytes.reduce(0, &+) }

/// A table with its header. `body` begins at offset 36.
func acpiTable(_ signature: String, _ body: [UInt8], revision: UInt8 = 5) -> [UInt8] {
    var table = Array(signature.utf8) + little(UInt64(36 + body.count), 4) + [revision, 0]
    table += Array("KANE  ".utf8) + Array("TESTTABL".utf8) + [UInt8](repeating: 0, count: 12) + body
    table[9] = checksum(table)
    return table
}

/// The root pointer, the XSDT, and the tables, each at an address of its own.
func acpiPieces(_ tables: [[UInt8]]) -> [Memory.Piece] {
    let addresses = tables.indices.map { UInt64(0x10_0000 + $0 * 0x1_0000) }
    let xsdt = acpiTable("XSDT", addresses.flatMap { little($0, 8) })
    var rsdp = Array("RSD PTR ".utf8) + [0] + Array("KANE  ".utf8) + [2] + little(0, 4) + little(36, 4)
    rsdp += little(0x2000, 8) + [0, 0, 0, 0]
    rsdp[8] = checksum(Array(rsdp[0..<20]))
    rsdp[32] = checksum(rsdp)
    return [Memory.Piece(address: 0x1000, bytes: rsdp), Memory.Piece(address: 0x2000, bytes: xsdt)]
        + zip(addresses, tables).map { Memory.Piece(address: $0, bytes: $1) }
}

func madt(_ entries: [[UInt8]], flags: UInt32 = 1) -> [UInt8] {
    acpiTable("APIC", little(0xfee0_0000, 4) + little(UInt64(flags), 4) + entries.flatMap { $0 })
}

func entry(_ type: UInt8, _ body: [UInt8]) -> [UInt8] { [type, UInt8(body.count + 2)] + body }
func localApic(_ id: UInt8, flags: UInt32 = 1) -> [UInt8] { entry(0, [id, id] + little(UInt64(flags), 4)) }
func x2apic(_ id: UInt32, flags: UInt32 = 1) -> [UInt8] {
    entry(9, [0, 0] + little(UInt64(id), 4) + little(UInt64(flags), 4) + little(UInt64(id), 4))
}
func ioApic(at address: UInt32, base: UInt32) -> [UInt8] {
    entry(1, [0, 0] + little(UInt64(address), 4) + little(UInt64(base), 4))
}
func override(_ source: UInt8, to line: UInt32, flags: UInt16) -> [UInt8] {
    entry(2, [0, source] + little(UInt64(line), 4) + little(UInt64(flags), 2))
}
func gicc(uid: UInt32, mpidr: UInt64, flags: UInt32 = 1, maintenance: UInt32 = 0, redistributor: UInt64 = 0) -> [UInt8] {
    var body = [UInt8](repeating: 0, count: 78)
    func put(_ offset: Int, _ value: UInt64, _ count: Int) {
        body.replaceSubrange(offset - 2..<offset - 2 + count, with: little(value, count))
    }
    put(8, UInt64(uid), 4)
    put(12, UInt64(flags), 4)
    put(56, UInt64(maintenance), 4)
    put(60, redistributor, 8)
    put(68, mpidr, 8)
    return entry(0x0b, body)
}
func gicd(at address: UInt64, version: UInt8 = 3) -> [UInt8] {
    entry(0x0c, [0, 0, 0, 0, 0, 0] + little(address, 8) + little(0, 4) + [version, 0, 0, 0])
}

/// A generic address.
func generic(space: UInt8, width: UInt8 = 8, access: UInt8 = 1, _ address: UInt64) -> [UInt8] {
    [space, width, 0, access] + little(address, 8)
}

func spcr(type: UInt8 = 0, _ address: [UInt8], interruptType: UInt8 = 0, irq: UInt8 = 0, line: UInt32 = 0) -> [UInt8] {
    acpiTable("SPCR", [type, 0, 0, 0] + address + [interruptType, irq] + little(UInt64(line), 4) + [UInt8](repeating: 0, count: 22))
}

func hpet(at address: UInt64) -> [UInt8] {
    acpiTable("HPET", little(0, 4) + generic(space: 0, address) + [0, 0, 0, 0])
}
