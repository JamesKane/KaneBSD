// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// ACPI's fixed tables. They are found by following addresses that firmware wrote, so each
// address is checked by the reader, each length against the table's own header and a
// limit, and each checksum. The offsets are those of the ACPI specification.

/// The memory that firmware left. The machine graph is below the memory code, so it is
/// handed a reader.
public protocol FirmwareMemory: ~Copyable {
    /// Nil when the bytes are not all in the memory map.
    @_lifetime(borrow self)
    borrowing func bytes(at: Address<Physical>, count: Int) -> RawSpan?
}

enum Acpi {
    static var tableLimit: Int { 1 << 20 }
    /// The most entries of the XSDT that are looked at.
    private static var entryLimit: Int { 128 }
    private static var headerSize: Int { 36 }

    /// The tables that are read, in this order.
    private static var fadt: Int { 0 }
    private static var madt: Int { 1 }
    private static var gtdt: Int { 2 }
    private static var hpet: Int { 3 }
    private static var mcfg: Int { 4 }
    private static var spcr: Int { 5 }

    /// As the four bytes read on a little-endian machine.
    private static func signature(_ table: Int) -> UInt32 {
        switch table {
        case fadt: 0x5043_4146   // "FACP"
        case madt: 0x4349_5041   // "APIC"
        case gtdt: 0x5444_5447   // "GTDT"
        case hpet: 0x5445_5048   // "HPET"
        case mcfg: 0x4746_434d   // "MCFG"
        default: 0x5243_5053     // "SPCR"
        }
    }
    private static var xsdtSignature: UInt32 { 0x5444_5358 }

    private static func sums(_ bytes: RawSpan) -> Bool {
        var sum: UInt8 = 0
        for index in 0..<bytes.byteCount { sum &+= bytes.load(fromByteOffset: index, as: UInt8.self) }
        return sum == 0
    }

    /// The table at `address`, checked. Nil after saying what is wrong with it.
    @_lifetime(borrow memory)
    private static func table<Memory: FirmwareMemory & ~Copyable>(
        _ memory: borrowing Memory, at address: UInt64, signature: UInt32, _ description: inout Description) -> RawSpan? {
        let source = SourceReference.table(signature: signature, offset: 0)
        guard let header = memory.bytes(at: Address(address), count: headerSize), header.byteCount >= headerSize,
              header.little32(0) == signature, let length = header.little32(4), length >= headerSize, length <= tableLimit,
              let all = memory.bytes(at: Address(address), count: Int(length)), all.byteCount >= Int(length) else {
            description.fault(.badTable, source: source, detail: address)
            return nil
        }
        let table = all.extracting(first: Int(length))
        guard sums(table) else {
            description.fault(.badChecksum, source: source, detail: address)
            return nil
        }
        return table
    }

    /// The XSDT's address, from the root pointer.
    private static func root<Memory: FirmwareMemory & ~Copyable>(_ memory: borrowing Memory, _ rsdp: UInt64) -> UInt64? {
        guard let first = memory.bytes(at: Address(rsdp), count: 36), first.byteCount >= 36,
              first.part(0, 8)!.matches("RSD PTR "), sums(first.extracting(first: 20)),
              // Before revision 2 there is no XSDT. UEFI's machines have it.
              first.byte(15)! >= 2, let length = first.little32(20), length >= 36, length <= 4096,
              let all = memory.bytes(at: Address(rsdp), count: Int(length)), all.byteCount >= Int(length),
              sums(all.extracting(first: Int(length))) else { return nil }
        return first.little64(24)
    }

    private struct Found {
        var addresses = InlineArray<6, UInt64>(repeating: 0)
    }

    /// What the FADT says that becomes blocks.
    private struct Fixed {
        var psci: PsciCall?
        var timer: RegisterRange?
        var isTimerWide = false
    }

    /// Writes the tables into `description`. False when there is no ACPI to read.
    static func parse<Memory: FirmwareMemory & ~Copyable>(
        _ memory: borrowing Memory, rsdp: UInt64, isa: Isa, console: ConsoleSetting?,
        into description: inout Description) throws(Errno) -> Bool {
        guard let xsdtAddress = root(memory, rsdp),
              let xsdt = table(memory, at: xsdtAddress, signature: xsdtSignature, &description) else { return false }
        for index in 0..<6 {
            description.identity.acpiOem[index] = xsdt.byte(10 + index)!
        }
        for index in 0..<8 { description.identity.acpiTable[index] = xsdt.byte(16 + index)! }

        var found = Found()
        let entries = (xsdt.byteCount - headerSize) / 8
        if entries > entryLimit { description.fault(.limit, source: .table(signature: xsdtSignature, offset: 0)) }
        for index in 0..<min(entries, entryLimit) {
            let address = xsdt.little64(headerSize + index * 8)!
            guard let header = memory.bytes(at: Address(address), count: headerSize), header.byteCount >= headerSize,
                  let name = header.little32(0) else {
                description.fault(.badTable, source: .table(signature: xsdtSignature, offset: 0), detail: address)
                continue
            }
            for wanted in 0..<6 where signature(wanted) == name && found.addresses[wanted] == 0 {
                found.addresses[wanted] = address
            }
        }

        description.addBlock(.bus, name: Name("/"), source: .table(signature: xsdtSignature, offset: 0))

        var fixed = Fixed()
        var spcrBlock: Int?
        for which in 0..<6 where found.addresses[which] != 0 {
            guard let bytes = table(memory, at: found.addresses[which], signature: signature(which), &description) else {
                continue
            }
            switch which {
            case fadt: fixed = readFadt(bytes, isa: isa, &description)
            case madt: readMadt(bytes, isa: isa, psci: fixed.psci, &description)
            case gtdt: if isa == .arm64 { readGtdt(bytes, &description) }
            case hpet: readHpet(bytes, &description)
            case mcfg: readMcfg(bytes, &description)
            default: spcrBlock = readSpcr(bytes, isa: isa, &description)
            }
        }
        if let timer = fixed.timer {
            description.addBlock(.timer(.acpiPowerManagement(isWide: fixed.isTimerWide)), name: Name("pm-timer"),
                                 source: .table(signature: signature(fadt), offset: 0))
            description.addEdge(.bus, .block(0))
            description.addRange(timer)
        }

        // The console: the loader's setting, then SPCR, then what every PC has.
        if let console {
            if let range = console.range {
                if let found = description.uart(at: console.address, isPorts: console.isPorts) {
                    description.console = found
                } else {
                    description.console = addUart(console.kind, range, isa: isa, &description)
                }
                return true
            }
            description.fault(.badConsole)
        }
        if let spcrBlock {
            description.console = spcrBlock
        } else if isa == .amd64 {
            description.console = addUart(.ns16550(stride: 1, width: 1), .ports(0x3f8, count: 8), isa: isa, &description)
        }
        return true
    }

    /// A UART that no table describes.
    private static func addUart(_ kind: UartKind, _ range: RegisterRange, isa: Isa,
                                _ description: inout Description) -> Int? {
        let block = description.addBlock(.uart(kind), name: Name("console"), source: .loader)
        description.addEdge(.bus, .block(0))
        description.addRange(range)
        // A PC's first two ports have their interrupts by custom.
        if isa == .amd64, case .ports(let port, _) = range, port == 0x3f8 || port == 0x2f8 {
            let line = description.legacyLines[port == 0x3f8 ? 4 : 3]
            description.addEdge(.interrupt(InterruptSpec(number: line.number, trigger: line.trigger)), .line(line.number))
        }
        return block
    }

    /// The blocks of this table have their place in it as their source.
    private static func source(_ which: Int, _ offset: Int) -> SourceReference {
        .table(signature: signature(which), offset: UInt32(truncatingIfNeeded: offset))
    }

    /// "ioapic@fec00000".
    private static func name(_ text: StaticString, at address: UInt64) -> Name {
        var name = Name(text)
        name.append(0x40)
        name.append(hex: address)
        return name
    }

    /// A block of registers from `base`, when they fit in the address space.
    private static func addRange(_ base: UInt64, _ size: UInt64, _ description: inout Description) {
        if size == 0 || base.addingReportingOverflow(size).overflow {
            return description.wrong(.badRegister, detail: base)
        }
        description.addRange(.memory(PhysicalRange(base: Address(base), size: size)))
    }

    // MARK: FADT

    private static func readFadt(_ table: RawSpan, isa: Isa, _ description: inout Description) -> Fixed {
        var fixed = Fixed()
        if isa == .arm64, let flags = table.little16(129), flags & 1 != 0 {
            fixed.psci = flags & 2 != 0 ? .hvc : .smc
            description.addBlock(.peer(.psci(fixed.psci!)), name: Name("psci"), source: source(fadt, 0))
            description.addEdge(.bus, .block(0))
        }
        if isa == .amd64 {
            fixed.isTimerWide = (table.little32(112) ?? 0) & 1 << 8 != 0
            // The newer field, a generic address, counts when it is there and set.
            if table.has(208, 12), let address = table.little64(212), address != 0 {
                if table.byte(208) == 1, address <= 0xfffc {
                    fixed.timer = .ports(UInt16(address), count: 4)
                } else if table.byte(208) == 0, address <= .max - 4 {
                    fixed.timer = .memory(PhysicalRange(base: Address(address), size: 4))
                }
            } else if let port = table.little32(76), port != 0, port <= 0xfffc, table.byte(91) == 4 {
                fixed.timer = .ports(UInt16(port), count: 4)
            }
        }
        return fixed
    }

    // MARK: MADT

    /// Each entry: its type, its offset and its length, which holds at least the two.
    private static func entries(_ table: RawSpan, _ description: inout Description,
                                _ body: (UInt8, Int, Int, inout Description) -> Void) -> Bool {
        var at = 44
        while at < table.byteCount {
            guard let type = table.byte(at), let length = table.byte(at + 1), length >= 2,
                  table.has(at, Int(length)) else { return false }
            body(type, at, Int(length), &description)
            at += Int(length)
        }
        return true
    }

    /// The MPS INTI flags: polarity in bits 0 and 1, trigger mode in bits 2 and 3. What
    /// they leave open is as the old bus had it: rising edges.
    private static func trigger(_ flags: UInt16) -> Trigger {
        let isLow = flags & 3 == 3
        if flags >> 2 & 3 == 3 { return isLow ? .levelLow : .levelHigh }
        return isLow ? .edgeFalling : .edgeRising
    }

    private static func readMadt(_ table: RawSpan, isa: Isa, psci: PsciCall?, _ description: inout Description) {
        guard table.byteCount >= 44, let localAddress = table.little32(36), let flags = table.little32(40) else {
            return description.fault(.badTable, source: source(madt, 0))
        }
        let isWhole: Bool
        switch isa {
        case .amd64:
            description.hasLegacyControllers = flags & 1 != 0
            isWhole = readApics(table, address: UInt64(localAddress), &description)
        case .arm64: isWhole = readGic(table, psci: psci, &description)
        case .riscv64: return
        }
        if !isWhole { description.fault(.badTable, source: source(madt, 0)) }
    }

    private static func addNonMaskable(_ entry: NonMaskable, _ description: inout Description) {
        if description.isCounting { return }
        do throws(Errno) { try description.nonMaskable.append(entry) } catch { description.fault(.limit) }
    }

    /// The CPU block, of an entry of the other type, that has this id.
    private static func otherEntry(_ table: RawSpan, id: UInt64, type: UInt8, _ description: borrowing Description) -> Int? {
        for place in 0..<description.blocks.count {
            let block = description.blocks[place]
            guard case .cpu(let cpu) = block.kind, cpu.hardwareId == id,
                  case .table(_, let offset) = block.source, table.byte(Int(offset)) != type else { continue }
            return place
        }
        return nil
    }

    private static func readApics(_ table: RawSpan, address: UInt64, _ description: inout Description) -> Bool {
        var address = address
        _ = entries(table, &description) { type, at, length, _ in
            if type == 5, length >= 12 { address = table.little64(at + 4)! }
        }
        let apic = description.addBlock(.interruptController(.localApic), name: name("lapic", at: address),
                                        source: source(madt, 0))
        description.addEdge(.bus, .block(0))
        addRange(address, 0x1000, &description)
        description.addBlock(.timer(.localApic), name: Name("lapic-timer"), source: source(madt, 0))
        description.addEdge(.bus, .block(0))
        if let apic {
            let spec = InterruptSpec(number: InterruptSpec.noNumber, trigger: .asIs)
            description.addEdge(.interrupt(spec), .block(UInt16(apic)))
        }

        var processors = 0
        return entries(table, &description) { type, at, length, description in
            switch type {
            case 0, 9:  // a processor's local APIC, or x2APIC
                guard length >= (type == 0 ? 8 : 16) else { return }
                let id = type == 0 ? UInt32(table.byte(at + 3)!) : table.little32(at + 4)!
                let uid = type == 0 ? UInt32(table.byte(at + 2)!) : table.little32(at + 12)!
                let flags = table.little32(at + (type == 0 ? 4 : 8))!
                // Enabled, or able to come online later.
                guard flags & 3 != 0 else { return }
                processors += 1
                if processors > 2 * Limits.blocks {
                    if processors == 2 * Limits.blocks + 1 { description.fault(.limit) }
                    return
                }
                let isEnabled = flags & 1 != 0
                let cpu = BlockKind.cpu(CpuDescription(hardwareId: UInt64(id), canStart: isEnabled, firmwareId: uid,
                                                       features: .none))
                if let other = otherEntry(table, id: UInt64(id), type: type, description) {
                    if isEnabled, description.blocks[other].isDisabled {
                        description.blocks[other].isDisabled = false
                        description.blocks[other].kind = cpu
                    }
                    return
                }
                var cpuName = Name("cpu@")
                cpuName.append(hex: UInt64(id))
                description.addBlock(cpu, name: cpuName, source: source(madt, at), isDisabled: !isEnabled)
                description.addEdge(.bus, .block(0))
            case 1:  // an I/O APIC
                guard length >= 12 else { return }
                let address = UInt64(table.little32(at + 4)!)
                description.addBlock(.interruptController(.ioApic(base: table.little32(at + 8)!)),
                                     name: name("ioapic", at: address), source: source(madt, at))
                description.addEdge(.bus, .block(0))
                addRange(address, 0x1000, &description)
            case 2:  // where an old line went
                guard length >= 10, table.byte(at + 2) == 0, let line = table.byte(at + 3), line < 16 else { return }
                description.legacyLines[Int(line)] = LegacyLine(number: table.little32(at + 4)!,
                                                                trigger: trigger(table.little16(at + 8)!))
            case 3:
                guard length >= 8 else { return }
                addNonMaskable(.line(table.little32(at + 4)!, trigger: trigger(table.little16(at + 2)!)), &description)
            case 4:
                guard length >= 6 else { return }
                let uid = table.byte(at + 2)!
                addNonMaskable(.pin(cpu: uid == 0xff ? nil : UInt32(uid), pin: table.byte(at + 5)!,
                                    trigger: trigger(table.little16(at + 3)!)), &description)
            case 10:
                guard length >= 12 else { return }
                let uid = table.little32(at + 4)!
                addNonMaskable(.pin(cpu: uid == .max ? nil : uid, pin: table.byte(at + 8)!,
                                    trigger: trigger(table.little16(at + 2)!)), &description)
            default: break
            }
        }
    }

    private static func readGic(_ table: RawSpan, psci: PsciCall?, _ description: inout Description) -> Bool {
        var distributor: UInt64?
        var version: UInt8 = 0
        var maintenance: UInt32 = 0
        var maintenanceTrigger = Trigger.levelHigh
        var hasRegions = false
        var processors = 0
        let isWhole = entries(table, &description) { type, at, length, description in
            switch type {
            case 0x0b:  // a CPU's interface
                guard length >= 76 else { return }
                let flags = table.little32(at + 12)!
                // Enabled, or able to come online later.
                guard flags & (1 | 1 << 3) != 0 else { return }
                if maintenance == 0 {
                    maintenance = table.little32(at + 56)!
                    maintenanceTrigger = flags & 1 << 2 != 0 ? .edgeRising : .levelHigh
                }
                processors += 1
                if processors > 2 * Limits.blocks {
                    if processors == 2 * Limits.blocks + 1 { description.fault(.limit) }
                    return
                }
                let isEnabled = flags & 1 != 0
                let id = table.little64(at + 68)! & 0xff_00ff_ffff
                var cpuName = Name("cpu@")
                cpuName.append(hex: id)
                let cpu = CpuDescription(hardwareId: id, canStart: isEnabled && psci != nil,
                                         firmwareId: table.little32(at + 8)!, features: .none)
                description.addBlock(.cpu(cpu), name: cpuName, source: source(madt, at), isDisabled: !isEnabled)
                description.addEdge(.bus, .block(0))
                if isEnabled, psci != nil { description.addEdge(.startedBy, .peer) }
            case 0x0c:  // the distributor
                guard length >= 24, distributor == nil else { return }
                distributor = table.little64(at + 8)!
                version = table.byte(at + 20)!
            case 0x0e: if length >= 16 { hasRegions = true }
            default: break
            }
        }
        if let distributor {
            // Version 1 and 2 are controllers that we do not know.
            let kind: BlockKind = version == 1 || version == 2 ? .unknown : .interruptController(.gicV3)
            let block = description.addBlock(kind, name: name("gic", at: distributor), source: source(madt, 0))
            description.distributor = block
            description.addEdge(.bus, .block(0))
            if maintenance != 0, let block {
                var spec = InterruptSpec(number: maintenance, trigger: maintenanceTrigger)
                spec.cellCount = 0
                description.addEdge(.interrupt(spec), .block(UInt16(block)))
            }
            addRange(distributor, 0x10000, &description)
            redistributors(table, hasRegions: hasRegions, stride: version >= 4 ? 0x40000 : 0x20000, &description)
        }
        _ = entries(table, &description) { type, at, length, description in
            guard type == 0x0f, length >= 16 else { return }
            let address = table.little64(at + 8)!
            description.addBlock(.interruptController(.gicIts), name: name("its", at: address), source: source(madt, at))
            description.addEdge(.bus, .block(0))
            addRange(address, 0x20000, &description)
        }
        return isWhole
    }

    /// The regions of redistributors, or else those given for each CPU, those that touch
    /// joined.
    private static func redistributors(_ table: RawSpan, hasRegions: Bool, stride: UInt64,
                                       _ description: inout Description) {
        var base: UInt64 = 0
        var size: UInt64 = 0
        var ranges = 0
        _ = entries(table, &description) { type, at, length, description in
            if hasRegions {
                if type == 0x0e, length >= 16, ranges <= Limits.rangesPerBlock {
                    ranges += 1
                    addRange(table.little64(at + 4)!, UInt64(table.little32(at + 12)!), &description)
                }
                return
            }
            guard type == 0x0b, length >= 76, let own = table.little64(at + 60), own != 0 else { return }
            if size != 0, own == base &+ size {
                size &+= stride
                return
            }
            if size != 0, ranges <= Limits.rangesPerBlock {
                ranges += 1
                addRange(base, size, &description)
            }
            (base, size) = (own, stride)
        }
        if size != 0 { addRange(base, size, &description) }
    }

    // MARK: The rest

    private static func readGtdt(_ table: RawSpan, _ description: inout Description) {
        guard table.byteCount >= 80 else { return description.fault(.badTable, source: source(gtdt, 0)) }
        description.addBlock(.timer(.armGeneric), name: Name("timer"), source: source(gtdt, 0))
        description.addEdge(.bus, .block(0))
        // In the order of the devicetree's binding, whose names they get.
        for index in 0..<5 {
            let offset = index < 4 ? 48 + index * 8 : 96
            guard let line = table.little32(offset), line != 0, let flags = table.little32(offset + 4) else { continue }
            let isLow = flags & 2 != 0
            let trigger: Trigger = flags & 1 != 0 ? (isLow ? .edgeFalling : .edgeRising) : (isLow ? .levelLow : .levelHigh)
            description.addEdge(.interrupt(InterruptSpec(number: line, trigger: trigger)), .line(line), index: index,
                                name: DeviceTree.timerName(index))
        }
    }

    private static func readHpet(_ table: RawSpan, _ description: inout Description) {
        guard table.byteCount >= 56, table.byte(40) == 0, let address = table.little64(44), address != 0 else {
            return description.fault(.badTable, source: source(hpet, 0))
        }
        description.addBlock(.timer(.hpet), name: name("hpet", at: address), source: source(hpet, 0))
        description.addEdge(.bus, .block(0))
        addRange(address, 0x400, &description)
    }

    private static func readMcfg(_ table: RawSpan, _ description: inout Description) {
        var at = 44
        var count = 0
        while table.has(at, 16) {
            if count == 256 { return description.fault(.limit, source: source(mcfg, at)) }
            count += 1
            let base = table.little64(at)!
            let first = UInt64(table.byte(at + 10)!), last = UInt64(table.byte(at + 11)!)
            // The base is that of bus 0, and each bus has 1 MiB.
            let (start, overflow) = base.addingReportingOverflow(first << 20)
            description.addBlock(.pciHost, name: name("pcie", at: base), source: source(mcfg, at))
            description.addEdge(.bus, .block(0))
            if overflow || last < first {
                description.wrong(.badRegister, detail: base)
            } else {
                addRange(start, (last - first + 1) << 20, &description)
            }
            at += 16
        }
    }

    private static func readSpcr(_ table: RawSpan, isa: Isa, _ description: inout Description) -> Int? {
        guard table.byteCount >= 58, let address = table.little64(44) else {
            description.fault(.badTable, source: source(spcr, 0))
            return nil
        }
        // Zero: there is no console.
        if address == 0 { return nil }
        let kind: BlockKind
        let isPorts = table.byte(40) == 1
        var stride: UInt64 = 1
        switch table.byte(36)! {
        case 0, 1, 0x12:
            let bits = table.byte(41)!
            if bits == 16 || bits == 32 || bits == 64 { stride = UInt64(bits / 8) }
            let access = table.byte(43)!
            let width: UInt8 = access >= 1 && access <= 4 ? 1 << (access - 1) : UInt8(stride)
            kind = .uart(.ns16550(stride: UInt8(stride), width: width))
        case 3, 0x0d, 0x0e: kind = .uart(.pl011)
        default: kind = .unknown
        }
        if table.byte(40)! > 1 || (isPorts && address > 0xfff8) {
            description.fault(.badTable, source: source(spcr, 0), detail: address)
            return nil
        }
        let block = description.addBlock(kind, name: name("uart", at: address), source: source(spcr, 0))
        description.addEdge(.bus, .block(0))
        if isPorts {
            description.addRange(.ports(UInt16(address), count: 8))
        } else {
            addRange(address, kind == .uart(.pl011) ? 0x1000 : 8 * stride, &description)
        }
        let types = table.byte(52)!
        let global = table.little32(54)!
        var spec: InterruptSpec?
        if isa == .amd64, types & 1 != 0, table.byte(53)! < 16 {
            let line = description.legacyLines[Int(table.byte(53)!)]
            spec = InterruptSpec(number: line.number, trigger: line.trigger)
        } else if isa == .amd64, types & 2 != 0 {
            spec = InterruptSpec(number: global, trigger: .edgeRising)
        } else if isa == .arm64, types & 8 != 0 {
            spec = InterruptSpec(number: global, trigger: .levelHigh)
        }
        if let spec { description.addEdge(.interrupt(spec), .line(spec.number)) }
        if case .uart = kind { return block }
        return nil
    }
}
