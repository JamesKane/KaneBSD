// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// Firmware is wrong often enough that being wrong is a normal input. A correction edits
// the description before it is resolved. This table is the only place a board's name
// appears.

/// What tells machines apart.
public struct MachineIdentity: BitwiseCopyable {
    /// The first `compatible` of the devicetree's root.
    public internal(set) var deviceTreeRoot = Name()
    /// The XSDT's OEM id and OEM table id.
    public internal(set) var acpiOem = InlineArray<6, UInt8>(repeating: 0)
    public internal(set) var acpiTable = InlineArray<8, UInt8>(repeating: 0)
}

enum MachineMatch: BitwiseCopyable {
    case deviceTree(StaticString)
    case acpi(oem: StaticString, table: StaticString)

    func matches(_ identity: MachineIdentity) -> Bool {
        switch self {
        case .deviceTree(let name): return identity.deviceTreeRoot.matches(name)
        case .acpi(let oem, let table):
            let first = oem.bytes, second = table.bytes
            guard first.byteCount == 6, second.byteCount == 8 else { return false }
            for index in 0..<6 where identity.acpiOem[index] != first.load(fromByteOffset: index, as: UInt8.self) {
                return false
            }
            for index in 0..<8 where identity.acpiTable[index] != second.load(fromByteOffset: index, as: UInt8.self) {
                return false
            }
            return true
        }
    }
}

enum Correction: BitwiseCopyable {
    /// The block of this name never starts.
    case disable(block: StaticString)
    /// The interrupt with this place among the block's is another.
    case replaceInterrupt(block: StaticString, index: UInt16, number: UInt32, trigger: Trigger)
}

/// Each correction names the machine, and how we know of the fault.
struct CorrectionEntry: BitwiseCopyable {
    let machine: MachineMatch
    let correction: Correction
    let why: StaticString
}

// The table is in `resolveMachine`. It is empty: M1's machines need none.

func apply(_ table: Span<CorrectionEntry>, to description: inout Description) {
    for entry in table.indices where table[entry].machine.matches(description.identity) {
        var applied = false
        for place in 0..<description.blocks.count {
            let block = description.blocks[place]
            let name = block.name.index == 0 ? Name() : description.names[Int(block.name.index) - 1]
            switch table[entry].correction {
            case .disable(let wanted):
                guard name.matches(wanted) else { continue }
                description.blocks[place].isDisabled = true
                applied = true
            case .replaceInterrupt(let wanted, let index, let number, let trigger):
                guard name.matches(wanted) else { continue }
                for at in Int(block.firstEdge)..<Int(block.firstEdge) + Int(block.edgeCount)
                    where description.edges[at].index == index {
                    guard case .interrupt(var spec) = description.edges[at].kind else { continue }
                    spec.number = number
                    spec.trigger = trigger
                    description.edges[at].kind = .interrupt(spec)
                    applied = true
                }
            }
        }
        if applied { log("machine: corrected: \(table[entry].why)") }
    }
}
