// SPDX-License-Identifier: BSD-2-Clause
// ELF files made by hand, and the parser used as `execve` will use it.
import KernelFoundation
@testable import Elf

struct Header {
    var type: UInt32 = 1, flags: UInt32 = 5
    var offset: UInt64 = 0, address: UInt64 = 0, fileSize: UInt64 = 0, memorySize: UInt64 = 0, alignment: UInt64 = 0x1000

    static func load(_ offset: UInt64, _ address: UInt64, _ fileSize: UInt64, _ memorySize: UInt64? = nil,
                     flags: UInt32 = 5, alignment: UInt64 = 0x1000) -> Header {
        Header(type: 1, flags: flags, offset: offset, address: address, fileSize: fileSize,
               memorySize: memorySize ?? fileSize, alignment: alignment)
    }
    static func interpreter(_ offset: UInt64, _ size: UInt64) -> Header {
        Header(type: 3, flags: 4, offset: offset, fileSize: size, memorySize: size, alignment: 1)
    }
    static func note(_ offset: UInt64, _ size: UInt64) -> Header {
        Header(type: 4, flags: 4, offset: offset, fileSize: size, memorySize: size, alignment: 4)
    }
    static func stack(flags: UInt32 = 6, size: UInt64 = 0) -> Header {
        Header(type: 0x6474_e551, flags: flags, memorySize: size, alignment: 16)
    }
    static func programHeaders(_ address: UInt64) -> Header {
        Header(type: 6, flags: 4, offset: 64, address: address, alignment: 8)
    }
}

func little(_ value: UInt64, _ count: Int) -> [UInt8] { (0..<count).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }

func put(_ bytes: inout [UInt8], _ at: Int, _ new: [UInt8]) {
    if bytes.count < at + new.count { bytes += [UInt8](repeating: 0, count: at + new.count - bytes.count) }
    bytes.replaceSubrange(at..<at + new.count, with: new)
}

struct File {
    var machine: UInt16 = 62
    var type: UInt16 = 2
    var osABI: UInt8 = 9
    var entry: UInt64 = 0x20_1000
    var headerOffset: UInt64 = 64
    var headers: [Header] = []
    var flags: UInt32 = 0
    var size = 0x3000
    /// Bytes at offsets, over all else.
    var parts: [(Int, [UInt8])] = []

    var bytes: [UInt8] {
        var file = [UInt8](repeating: 0, count: size)
        put(&file, 0, [0x7f, 0x45, 0x4c, 0x46, 2, 1, 1, osABI])
        put(&file, 16, little(UInt64(type), 2) + little(UInt64(machine), 2) + little(1, 4))
        put(&file, 24, little(entry, 8) + little(headerOffset, 8) + little(0, 8) + little(UInt64(flags), 4))
        put(&file, 52, little(64, 2) + little(56, 2) + little(UInt64(headers.count), 2))
        if headerOffset < 1 << 20 {
            for (index, h) in headers.enumerated() {
                put(&file, Int(headerOffset) + 56 * index,
                    little(UInt64(h.type), 4) + little(UInt64(h.flags), 4) + little(h.offset, 8) + little(h.address, 8)
                        + little(h.address, 8) + little(h.fileSize, 8) + little(h.memorySize, 8) + little(h.alignment, 8))
            }
        }
        for (at, part) in parts { put(&file, at, part) }
        return file
    }
}

func note(_ name: String, _ type: UInt32, _ description: [UInt8], nameSize: UInt32? = nil, size: UInt32? = nil) -> [UInt8] {
    var name = Array(name.utf8) + [0]
    let declared = nameSize ?? UInt32(name.count)
    while name.count % 4 != 0 { name.append(0) }
    var bytes = little(UInt64(declared), 4) + little(UInt64(size ?? UInt32(description.count)), 4)
    bytes += little(UInt64(type), 4) + name + description
    while bytes.count % 4 != 0 { bytes.append(0) }
    return bytes
}
func abiNote(_ release: UInt32 = 1_500_000) -> [UInt8] { note("FreeBSD", 1, little(UInt64(release), 4)) }
func featureNote(_ flags: UInt32) -> [UInt8] { note("FreeBSD", 4, little(UInt64(flags), 4)) }
func gnuNote(_ words: [UInt32]) -> [UInt8] { note("GNU", 1, words.flatMap { little(UInt64($0), 4) }) }

// MARK: - As `execve` uses it

struct Mapping: Equatable {
    var start: UInt64, length: UInt64
    var protection: UInt8
    /// Nil: zeros.
    var offset: UInt64?
}
struct Copy: Equatable { var address: UInt64, offset: UInt64, length: UInt64 }

struct Program: Equatable {
    var entry: UInt64 = 0, programHeaders: UInt64 = 0, firstPage: UInt64 = 0
    var start: UInt64 = 0, end: UInt64 = 0
    var textAddress: UInt64 = 0, textSize: UInt64 = 0, dataAddress: UInt64 = 0, dataSize: UInt64 = 0
    var totalSize: UInt64 = 0, breakStart: UInt64 = 0
    var mapSize: UInt64 = 0, alignment: UInt64 = 4096
    var isRelocatable = false
    var interpreter: [UInt8]? = nil
    var stackProtection: UInt8? = nil, stackSize: UInt64 = 0
    var abi: ElfABI? = nil, release: Int32 = 0, featureControl: UInt32? = nil
    var mappings: [Mapping] = []
    var copies: [Copy] = []
}

enum Outcome: Equatable {
    case loaded(Program)
    case refused(Int32, late: Bool)
}

func refusal(_ error: ElfError) -> Outcome { .refused(error.errno.rawValue, late: error.isAfterCommit) }

func part(_ file: [UInt8], _ range: ElfFileRange) -> [UInt8] {
    let start = Int(min(range.offset, UInt64(file.count)))
    return Array(file[start..<min(file.count, start + range.length)])
}

func program(_ file: [UInt8], _ machine: ElfMachine = .amd64, role: ElfRole = .program, base: UInt64? = nil,
             maximumAlignment: UInt64? = nil) throws(ElfError) -> Program {
    let page = Array(file.prefix(4096))
    let header = try ElfHeader(page: page.span.bytes, for: machine)
    let table = header.programHeadersToRead.map { part(file, $0) } ?? []
    let image = try ElfImage(header, page: page.span.bytes, table: table.span.bytes, fileSize: UInt64(file.count),
                             role: role, maximumAlignment: maximumAlignment)
    var result = Program()
    switch image.interpreter {
    case .page(let range): result.interpreter = Array(page[range])
    case .read(let range):
        let read = part(file, range)
        result.interpreter = Array(read.prefix(ElfImage.pathLength(read.span.bytes)))
    case nil: break
    }
    if role == .program {
        var search = ElfNoteSearch()
        var asked = 0
        while let wanted = search.next(image) {
            // Each segment of notes is read at most twice, and then once more.
            asked += 1
            precondition(asked <= 3 * 128 && wanted.length <= 4096 && wanted.offset + UInt64(wanted.length) <= file.count)
            let read = part(file, wanted)
            search.give(read.span.bytes, image)
        }
        let path = result.interpreter ?? []
        let brand = try search.brand(image, path: path.span.bytes)
        (result.abi, result.release, result.featureControl) = (brand.abi, brand.release, brand.featureControl)
    }
    let moved = image.isRelocatable ? base ?? machine.pieBase : 0
    let layout = try image.load(base: moved)
    result.entry = layout.entry
    result.programHeaders = layout.programHeaders
    result.firstPage = layout.firstPage
    (result.start, result.end) = (layout.start, layout.end)
    (result.textAddress, result.textSize) = (layout.textAddress, layout.textSize)
    (result.dataAddress, result.dataSize) = (layout.dataAddress, layout.dataSize)
    (result.totalSize, result.breakStart) = (layout.totalSize, layout.breakStart)
    (result.mapSize, result.alignment, result.isRelocatable) = (image.mapSize, image.alignment, image.isRelocatable)
    result.stackProtection = image.stack?.protection.rawValue
    result.stackSize = image.stack?.size ?? 0
    for index in 0..<header.programHeaderCount {
        guard let segment = try image.segment(at: index, base: moved) else { continue }
        let protection = segment.protection.rawValue
        if segment.file.length != 0 {
            result.mappings.append(Mapping(start: segment.file.address, length: segment.file.length,
                                           protection: protection, offset: segment.file.offset))
        }
        if segment.zeroLength != 0 {
            result.mappings.append(Mapping(start: segment.zeroAddress, length: segment.zeroLength, protection: protection))
        }
        if segment.copyLength != 0 {
            result.copies.append(Copy(address: segment.zeroAddress, offset: segment.copyOffset, length: segment.copyLength))
        }
    }
    return result
}

func run(_ file: [UInt8], _ machine: ElfMachine = .amd64, role: ElfRole = .program, base: UInt64? = nil,
         maximumAlignment: UInt64? = nil) -> Outcome {
    do throws(ElfError) {
        return .loaded(try program(file, machine, role: role, base: base, maximumAlignment: maximumAlignment))
    } catch {
        return refusal(error)
    }
}
