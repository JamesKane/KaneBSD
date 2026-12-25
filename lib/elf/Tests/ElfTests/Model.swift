// SPDX-License-Identifier: BSD-2-Clause
// A second reading of stock's sys/kern/imgact_elf.c, written apart from the parser and as
// plain as can be: it has the whole file in memory, keeps the brands in a table, and builds
// a list of what is mapped. What it and the parser say must be the same.
@testable import Elf

private let enoexec: Int32 = 8, eio: Int32 = 5, einval: Int32 = 22, efault: Int32 = 14

private struct No: Error {
    let errno: Int32
    var late = false
}

private struct Entry { var type: UInt64, flags: UInt64, offset: UInt64, vaddr: UInt64, filesz: UInt64, memsz: UInt64, align: UInt64 }

private func number(_ bytes: [UInt8], _ at: Int, _ count: Int) -> UInt64 {
    var value: UInt64 = 0
    for i in (0..<count).reversed() { value = value << 8 | (at + i < bytes.count ? UInt64(bytes[at + i]) : 0) }
    return value
}

private func add(_ a: UInt64, _ b: UInt64) throws -> UInt64 {
    let (sum, overflow) = a.addingReportingOverflow(b)
    if overflow { throw No(errno: enoexec, late: true) }
    return sum
}
private func down(_ a: UInt64) -> UInt64 { a / 4096 * 4096 }
private func up(_ a: UInt64) throws -> UInt64 { down(try add(a, 4095)) }

/// `vn_rdwr` without `aresid`.
private func read(_ file: [UInt8], _ offset: UInt64, _ length: UInt64) throws -> [UInt8] {
    if offset >= 1 << 63 { throw No(errno: einval) }
    if offset + length > UInt64(file.count) { throw No(errno: eio) }
    return Array(file[Int(offset)..<Int(offset + length)])
}

private struct Brand {
    var abi: ElfABI
    var interpreter: String
    var noteName: String
    var descriptionSize: UInt64
    var noteIsMandatory: Bool
}

private func brands(_ machine: ElfMachine) -> [Brand] {
    let first = Brand(abi: .freebsd, interpreter: "/libexec/ld-elf.so.1", noteName: "FreeBSD", descriptionSize: 4,
                      noteIsMandatory: false)
    if machine != .amd64 { return [first] }
    var old = first
    old.interpreter = "/usr/libexec/ld-elf.so.1"
    return [first, old, Brand(abi: .kfreebsd, interpreter: "/lib/ld-kfreebsd-x86-64.so.1", noteName: "GNU",
                              descriptionSize: 16, noteIsMandatory: true)]
}

/// `parse_notes`: the description of the first note that fits, or nil.
private func description(_ file: [UInt8], _ page: [UInt8], _ segment: Entry, _ name: String, _ size: UInt64,
                         _ type: UInt64) -> [UInt8]? {
    if segment.filesz > 4096 { return nil }
    var buffer: [UInt8]
    var at: Int
    if segment.offset > 4096 || segment.filesz > 4096 - segment.offset {
        guard let bytes = try? read(file, segment.offset, segment.filesz) else { return nil }
        buffer = bytes
        at = 0
    } else {
        buffer = Array(page[0..<Int(segment.offset + segment.filesz)])
        at = Int(segment.offset)
    }
    let wanted = Array(name.utf8) + [0]
    while at < buffer.count {
        if at % 4 != 0 || buffer.count - at < 12 { return nil }
        let namesz = number(buffer, at, 4), descsz = number(buffer, at + 4, 4)
        let roundedName = (namesz + 3) / 4 * 4
        if namesz == UInt64(wanted.count) && descsz == size && number(buffer, at + 8, 4) == type {
            let desc = at + 12 + Int(roundedName)
            if desc + Int(descsz) <= buffer.count && Array(buffer[at + 12..<at + 12 + wanted.count]) == wanted {
                return Array(buffer[desc..<desc + Int(descsz)])
            }
        }
        if namesz >= 0xffff_fffd || descsz >= 0xffff_fffd { return nil }
        at += 12 + Int(roundedName) + Int((descsz + 3) / 4 * 4)
    }
    return nil
}

/// `get_brandinfo`, with `check_note` in it.
private func brand(_ file: [UInt8], _ page: [UInt8], _ entries: [Entry], _ machine: ElfMachine,
                   _ interpreter: [UInt8]?) throws -> (ElfABI, Int32, UInt32?) {
    var fallback: (ElfABI, Int32, UInt32?)? = nil
    var release: Int32 = 0
    var control: UInt32? = nil
    for bi in brands(machine) {
        release = 0
        control = nil
        var found = false
        for segment in entries where segment.type == 4 {
            guard let desc = description(file, page, segment, bi.noteName, bi.descriptionSize, 1) else { continue }
            if bi.abi == .kfreebsd {
                if number(desc, 0, 4) != 3 { continue }
                let value = number(desc, 4, 4) * 100_000 &+ number(desc, 8, 4) * 1000 &+ number(desc, 12, 4)
                release = Int32(truncatingIfNeeded: value)
            } else {
                release = Int32(truncatingIfNeeded: number(desc, 0, 4))
            }
            found = true
            break
        }
        if !found { continue }
        for segment in entries where segment.type == 4 {
            if let desc = description(file, page, segment, "FreeBSD", 4, 4) {
                control = UInt32(number(desc, 0, 4))
                break
            }
        }
        if fallback == nil && interpreter != nil && interpreter! != Array(bi.interpreter.utf8) {
            fallback = (bi.abi, release, control)
            continue
        }
        return (bi.abi, release, control)
    }
    if let fallback {
        // What the last brand left in `osrel` is what counts, and there is only the one
        // brand left that could have changed it.
        return (fallback.0, release, control)
    }
    let old = Array(page[8..<16]) == Array("FreeBSD\u{0}".utf8)
    for bi in brands(machine) where !bi.noteIsMandatory {
        if page[7] == 9 || old { return (bi.abi, 0, nil) }
    }
    if let interpreter {
        for bi in brands(machine) where !bi.noteIsMandatory && interpreter == Array(bi.interpreter.utf8) {
            return (bi.abi, 0, nil)
        }
    }
    throw No(errno: enoexec)
}

private func model(_ file: [UInt8], _ machine: ElfMachine, _ role: ElfRole, _ base: UInt64?) throws -> Program {
    var page = Array(file.prefix(4096))
    page += [UInt8](repeating: 0, count: 4096 - page.count)

    let machines: [ElfMachine: UInt64] = [.amd64: 62, .arm64: 183, .riscv64: 243]
    if Array(page[0..<7]) != [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1] { throw No(errno: enoexec) }
    let type = number(page, 16, 2)
    if number(page, 54, 2) != 56 || number(page, 20, 4) != 1 || number(page, 18, 2) != machines[machine]!
        || (type != 2 && type != 3) { throw No(errno: enoexec) }
    let phoff = number(page, 32, 8), phnum = number(page, 56, 2), length = phnum * 56
    if phoff.addingReportingOverflow(length).overflow || phnum > 128 { throw No(errno: enoexec) }

    var table: [UInt8] = []
    if phoff <= 4096 && length <= 4096 - phoff && phoff % 8 == 0 {
        table = Array(page[Int(phoff)..<Int(phoff + length)])
    } else if length > 0 {
        table = try read(file, phoff, length)
    }
    var entries: [Entry] = []
    for i in 0..<Int(phnum) {
        let at = i * 56
        entries.append(Entry(type: number(table, at, 4), flags: number(table, at + 4, 4), offset: number(table, at + 8, 8),
                             vaddr: number(table, at + 16, 8), filesz: number(table, at + 32, 8),
                             memsz: number(table, at + 40, 8), align: number(table, at + 48, 8)))
    }

    var result = Program()
    let isProgram = role == .program
    var baddr: UInt64? = nil
    var proghdr: UInt64? = 0
    let largest: UInt64 = machine == .riscv64 ? 1 << 22 : 1 << 30
    for p in entries {
        if p.type == 1 {
            if baddr == nil { baddr = p.vaddr }
            if !isProgram { continue }
            if (p.align != 0 && p.align.nonzeroBitCount != 1) || p.align > largest { throw No(errno: enoexec) }
            result.alignment = max(result.alignment, p.align)
            if result.mapSize.addingReportingOverflow(p.memsz).overflow { throw No(errno: enoexec) }
            result.mapSize += p.memsz
            if p.offset == 0 && phoff + length <= p.filesz {
                proghdr = p.vaddr.addingReportingOverflow(phoff).overflow ? nil : p.vaddr + phoff
            }
        } else if p.type == 3 && isProgram {
            if result.interpreter != nil { throw No(errno: enoexec) }
            if p.filesz < 2 || p.filesz > 4096 { throw No(errno: enoexec) }
            var bytes: [UInt8]
            if p.offset > 4096 || p.filesz > 4096 - p.offset {
                bytes = try read(file, p.offset, p.filesz)
            } else {
                bytes = Array(page[Int(p.offset)..<Int(p.offset + p.filesz)])
                if bytes.last != 0 { throw No(errno: enoexec) }
            }
            result.interpreter = Array(bytes.prefix { $0 != 0 })
        } else if p.type == 0x6474_e551 && isProgram {
            let protection = UInt8(p.flags & 1 != 0 ? 4 : 0) | UInt8(p.flags & 2 != 0 ? 2 : 0) | UInt8(p.flags & 4 != 0 ? 1 : 0)
            if protection & 3 != 3 { throw No(errno: enoexec) }
            result.stackProtection = protection
            result.stackSize = p.memsz
        } else if p.type == 6 && isProgram {
            proghdr = p.vaddr
        }
    }
    if isProgram {
        (result.abi, result.release, result.featureControl) = try brand(file, page, entries, machine, result.interpreter)
    }
    result.isRelocatable = type == 3 && (!isProgram || (baddr ?? 0) == 0)
    let rbase = result.isRelocatable ? base ?? machine.pieBase : 0

    var isFirst = true
    for p in entries where p.type == 1 && p.memsz != 0 {
        let protection = UInt8(p.flags & 1 != 0 ? 4 : 0) | UInt8(p.flags & 2 != 0 ? 2 : 0) | UInt8(p.flags & 4 != 0 ? 1 : 0)
        let size = UInt64(file.count)
        if (p.filesz != 0 && (p.offset > size || p.filesz > size - p.offset)) || p.filesz > p.memsz {
            throw No(errno: enoexec, late: true)
        }
        let vmaddr = try add(p.vaddr, rbase)
        let vmend = try add(vmaddr, p.memsz)

        func insert(_ start: UInt64, _ end: UInt64, _ offset: UInt64?) throws {
            if start >= end { return }
            if result.mappings.contains(where: { start < $0.start + $0.length && $0.start < end }) {
                throw No(errno: einval, late: true)
            }
            result.mappings.append(Mapping(start: start, length: end - start, protection: protection, offset: offset))
        }
        var mapLength: UInt64 = 0
        if p.filesz != 0 {
            mapLength = (p.memsz > p.filesz ? down(p.offset + p.filesz) : try up(p.offset + p.filesz)) - down(p.offset)
        }
        var isDone = false
        if mapLength != 0 {
            try insert(down(vmaddr), try add(down(vmaddr), mapLength), down(p.offset))
            isDone = p.memsz == p.filesz
        }
        if !isDone {
            let start = down(vmaddr + p.filesz)
            try insert(start, try up(vmend), nil)
            let copy = p.filesz == 0 ? 0 : p.offset + p.filesz - down(p.offset + p.filesz)
            if copy != 0 {
                if protection & 2 == 0 { throw No(errno: efault, late: true) }
                result.copies.append(Copy(address: start, offset: down(p.offset + p.filesz), length: copy))
            }
        }

        let segment = down(vmaddr)
        let pages = try up(p.memsz + (vmaddr - segment))
        let end = try add(segment, pages)
        if protection & 4 != 0 && result.textSize < pages {
            (result.textAddress, result.textSize) = (segment, pages)
        } else {
            (result.dataAddress, result.dataSize) = (segment, pages)
        }
        result.totalSize = try add(result.totalSize, pages)
        if isFirst {
            (result.firstPage, result.start) = (segment, segment)
            isFirst = false
        }
        result.start = min(result.start, segment)
        result.end = max(result.end, end)
    }
    if result.dataAddress == 0 && result.dataSize == 0 {
        (result.dataAddress, result.dataSize) = (result.textAddress, result.textSize)
    }
    result.breakStart = try add(result.dataAddress, result.dataSize)
    result.entry = try add(number(page, 24, 8), rbase)
    guard let headers = proghdr else { throw No(errno: enoexec, late: true) }
    result.programHeaders = try add(headers, rbase)
    return result
}

func modelled(_ file: [UInt8], _ machine: ElfMachine = .amd64, role: ElfRole = .program, base: UInt64? = nil) -> Outcome {
    do {
        return .loaded(try model(file, machine, role, base))
    } catch let no as No {
        return .refused(no.errno, late: no.late)
    } catch {
        fatalError()
    }
}
