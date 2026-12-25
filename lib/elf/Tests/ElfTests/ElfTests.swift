// SPDX-License-Identifier: BSD-2-Clause
// Every rule and every defect, with files made by hand. Each is also given to the model.
import Testing
@testable import Elf

/// The parser's outcome, which the model must share.
private func outcome(_ file: File, _ machine: ElfMachine = .amd64, role: ElfRole = .program,
                     sourceLocation: SourceLocation = #_sourceLocation) -> Outcome {
    let bytes = file.bytes
    let result = run(bytes, machine, role: role)
    #expect(result == modelled(bytes, machine, role: role), sourceLocation: sourceLocation)
    return result
}

private func defect(_ file: File, _ error: ElfError, _ machine: ElfMachine = .amd64, role: ElfRole = .program,
                    sourceLocation: SourceLocation = #_sourceLocation) {
    var thrown: ElfError? = nil
    do throws(ElfError) { _ = try program(file.bytes, machine, role: role) } catch { thrown = error }
    #expect(thrown == error, sourceLocation: sourceLocation)
    #expect(outcome(file, machine, role: role, sourceLocation: sourceLocation) == refusal(error),
            sourceLocation: sourceLocation)
}

private func loaded(_ file: File, _ machine: ElfMachine = .amd64, role: ElfRole = .program,
                    sourceLocation: SourceLocation = #_sourceLocation) -> Program {
    switch outcome(file, machine, role: role, sourceLocation: sourceLocation) {
    case .loaded(let program): return program
    case .refused(let errno, let late):
        Issue.record("refused with \(errno), late \(late)", sourceLocation: sourceLocation)
        return Program()
    }
}

/// Text and data, as `ld.lld` lays a static program out.
private func good() -> File {
    var file = File()
    file.headers = [.load(0, 0x20_0000, 0x1800, flags: 5), .load(0x2000, 0x20_2000, 0x200, 0x3000, flags: 6), .stack()]
    return file
}

@Test func aPlainProgram() {
    let p = loaded(good())
    #expect(p.entry == 0x20_1000)
    #expect(p.programHeaders == 0x20_0040)
    #expect(p.mappings == [
        Mapping(start: 0x20_0000, length: 0x2000, protection: 5, offset: 0),
        Mapping(start: 0x20_2000, length: 0x3000, protection: 3, offset: nil),
    ])
    #expect(p.copies == [Copy(address: 0x20_2000, offset: 0x2000, length: 0x200)])
    #expect((p.textAddress, p.textSize) == (0x20_0000, 0x2000))
    #expect((p.dataAddress, p.dataSize) == (0x20_2000, 0x3000))
    #expect(p.breakStart == 0x20_5000)
    #expect(p.totalSize == 0x5000)
    #expect(p.mapSize == 0x4800)
    #expect((p.start, p.end, p.firstPage) == (0x20_0000, 0x20_5000, 0x20_0000))
    #expect(p.abi == .freebsd && p.release == 0 && p.featureControl == nil)
    #expect(p.stackProtection == 3 && p.stackSize == 0)
    #expect(p.interpreter == nil && !p.isRelocatable)
}

@Test func theIdentification() {
    var file = good()
    file.parts = [(0, [0x7e])]
    defect(file, .magic)
    for (at, value) in [(4, 1), (5, 2), (6, 0)] as [(Int, UInt8)] {
        file.parts = [(at, [value])]
        defect(file, .identification)
    }
    file.parts = [(54, [32, 0])]
    defect(file, .headerSize)
    file.parts = [(20, [2])]
    defect(file, .version)
    file.parts = [(16, [1])]
    defect(file, .type)
    file.parts = [(16, [4])]
    defect(file, .type)
    // Stock does not look at `e_ehsize`, nor at the sections' sizes.
    file.parts = [(52, [1, 2]), (58, [9, 9, 9, 9, 9, 9])]
    _ = loaded(file)
    file.parts = []
    file.size = 0
    file.headers = []
    #expect(run([]) == refusal(.magic))
    #expect(run([0x7f, 0x45, 0x4c, 0x46]) == refusal(.identification))
}

@Test func eachMachine() {
    for (machine, number, alignment) in [(ElfMachine.amd64, 62, 1 << 30), (.arm64, 183, 1 << 30),
                                         (.riscv64, 243, 1 << 22)] as [(ElfMachine, UInt16, UInt64)] {
        var file = good()
        file.machine = number
        _ = loaded(file, machine)
        for other in [ElfMachine.amd64, .arm64, .riscv64] where other != machine {
            defect(file, .machine, other)
        }
        file.headers[0].alignment = alignment
        #expect(loaded(file, machine).alignment == alignment)
        file.headers[0].alignment = alignment << 1
        defect(file, .alignment, machine)
        file.headers[0].alignment = 0x3000
        defect(file, .alignment, machine)
        // Zero passes stock's `powerof2`.
        file.headers[0].alignment = 0
        _ = loaded(file, machine)
        #expect(machine.pieBase == (machine == .amd64 ? 0x102_1000 : 0x10_0000))
    }
    var file = good()
    file.headers[0].alignment = 1 << 30
    #expect(run(file.bytes, maximumAlignment: 1 << 22) == refusal(.alignment))
}

@Test func theNumberAndPlaceOfHeaders() {
    var file = good()
    file.headers += Array(repeating: Header(type: 0), count: 125)
    file.size = 0x3000
    #expect(file.headers.count == 128)
    // 7168 bytes of headers do not fit in the page: they are read.
    file.headers[0].fileSize = 0x2000
    file.headers[0].memorySize = 0x2000
    let p = loaded(file)
    #expect(p.programHeaders == 0x20_0040)
    file.headers.append(Header(type: 0))
    defect(file, .tooManyHeaders)

    // Beyond the first page, and at a place that is not a multiple of 8: read, not refused.
    for offset in [0x1000, 0x2400, 68, 4090] as [UInt64] {
        file = good()
        file.headerOffset = offset
        file.headers[1] = .load(0x2000, 0x20_2000, 0x200, 0x3000, flags: 6)
        file.headers[0] = .load(0x800, 0x20_0800, 0x800, flags: 5)
        let read = loaded(file)
        #expect(read.mappings.count == 2 && read.programHeaders == 0)
    }
    file = good()
    file.headerOffset = 0x10_0000
    defect(file, .headersOutsideFile)
    // A file that ends within the headers.
    file.headerOffset = 0x2000
    let cut = Array(file.bytes.prefix(0x2000 + 100))
    #expect(run(cut) == refusal(.headersOutsideFile) && run(cut) == modelled(cut))
    file.headerOffset = 1 << 63
    defect(file, .negativeOffset)
    file.headerOffset = UInt64.max - 100
    defect(file, .headersWrap)
    file.headers = []
    file.headerOffset = UInt64.max
    // No headers at all: stock maps nothing, and the process faults at its entry.
    #expect(loaded(file).mappings.isEmpty)
}

@Test func segmentsThatAreOddAndTaken() {
    // Out of order: taken, and the first header's page is the one that counts as first.
    var file = good()
    file.headers = [.load(0x2000, 0x20_2000, 0x200, flags: 6), .load(0, 0x20_0000, 0x1800, flags: 5)]
    var p = loaded(file)
    #expect(p.firstPage == 0x20_2000 && p.start == 0x20_0000 && p.end == 0x20_3000)

    // Without bytes in memory: not mapped. It still counts for the sum and the alignment.
    file = good()
    file.headers.insert(.load(0x9999_9999, 0x20_0000, 0, 0, alignment: 0x20_0000), at: 0)
    p = loaded(file)
    #expect(p.mappings.count == 2 && p.alignment == 0x20_0000 && p.firstPage == 0x20_0000)

    // Without bytes in the file: zeros, and the offset is not looked at.
    file = good()
    file.headers[1] = .load(UInt64.max, 0x20_2010, 0, 0x3000, flags: 6)
    p = loaded(file)
    #expect(p.mappings.last == Mapping(start: 0x20_2000, length: 0x4000, protection: 3, offset: nil))
    #expect(p.copies.isEmpty)

    // Sizes that are not whole pages, and no zeros: the last page has the file's next bytes.
    file = good()
    file.headers = [.load(0x123, 0x20_0123, 0x1001)]
    p = loaded(file)
    #expect(p.mappings == [Mapping(start: 0x20_0000, length: 0x2000, protection: 5, offset: 0)])
    #expect(p.copies.isEmpty)

    // Zeros within the page where the file's bytes begin: no page of the file is mapped.
    file = good()
    file.headers = [.load(0x1100, 0x20_0100, 0x10, 0x20, flags: 6)]
    p = loaded(file)
    #expect(p.mappings == [Mapping(start: 0x20_0000, length: 0x1000, protection: 3, offset: nil)])
    #expect(p.copies == [Copy(address: 0x20_0000, offset: 0x1000, length: 0x110)])

    // Offset and address at different places in their pages: the pages of each are taken,
    // and the bytes are not where the header says. Stock says nothing.
    file = good()
    file.headers = [.load(0x1800, 0x20_0000, 0x1000)]
    p = loaded(file)
    #expect(p.mappings == [Mapping(start: 0x20_0000, length: 0x2000, protection: 5, offset: 0x1000)])

    // The largest segment that runs is the text. An executable one that is no larger is data.
    file = good()
    file.headers = [.load(0, 0x20_0000, 0x1000, 0x2000, flags: 7), .load(0x1000, 0x30_0000, 0x1000, flags: 5)]
    p = loaded(file)
    #expect((p.textAddress, p.textSize, p.dataAddress, p.dataSize) == (0x20_0000, 0x2000, 0x30_0000, 0x1000))
    // Of two that are as large, the first is the text.
    file.headers = [.load(0, 0x20_0000, 0x1000), .load(0x1000, 0x30_0000, 0x1000)]
    p = loaded(file)
    #expect((p.textAddress, p.dataAddress, p.breakStart) == (0x20_0000, 0x30_0000, 0x30_1000))
    // Only text: it is the data too, and the break follows it.
    file.headers = [.load(0, 0x20_0000, 0x1000, 0x2000, flags: 7)]
    p = loaded(file)
    #expect((p.dataAddress, p.dataSize, p.breakStart) == (0x20_0000, 0x2000, 0x20_2000))
}

@Test func segmentsThatAreRefused() {
    // Two on one page, and one over another. Stock finds it with the old memory gone.
    var file = good()
    file.headers = [.load(0, 0x20_0000, 0x800), .load(0x800, 0x20_0800, 0x800, flags: 6)]
    defect(file, .overlap)
    file.headers = [.load(0, 0x20_0000, 0x3000), .load(0x1000, 0x20_1000, 0x1000)]
    defect(file, .overlap)
    file.headers = [.load(0, 0x20_0000, 0x1000, 0x4000, flags: 6), .load(0x2000, 0x20_2000, 0x1000)]
    defect(file, .overlap)
    // Its own two parts: the file's pages run one further than the address's.
    file.headers = [.load(0x1fff, 0x20_0000, 0x1001, 0x3000, flags: 6)]
    defect(file, .overlap)

    file.headers = [.load(0x2000, 0x20_0000, 0x1001)]
    defect(file, .truncated)
    file.headers = [.load(0x4000, 0x20_0000, 1)]
    defect(file, .truncated)
    file.headers = [.load(UInt64.max - 4, 0x20_0000, 16)]
    defect(file, .truncated)
    file.headers = [.load(0, 0x20_0000, 0x1000, 0xfff)]
    defect(file, .fileLargerThanMemory)
    // The rest of a page cannot be written into a segment that may not be written.
    file.headers = [.load(0, 0x20_0000, 0x1800, 0x2000, flags: 5)]
    defect(file, .unwritableTail)
    file.headers = [.load(0, 0x20_0000, 0x1000, 0x2000, flags: 5)]
    _ = loaded(file)

    for address in [UInt64.max, UInt64.max - 0x800] {
        file.headers = [.load(0, address, 0x100, 0x1000, flags: 6)]
        defect(file, .addressOverflow)
    }
    file.headers = [.load(0, 0x20_0000, 0x1000, UInt64.max, flags: 6)]
    defect(file, .addressOverflow)
    file.headers = [.load(0, 0x20_0000, 0, UInt64.max), .load(0, 0x40_0000, 0, 2)]
    defect(file, .mapSizeOverflow)

    file = good()
    file.entry = UInt64.max
    file.type = 3
    file.headers[0].address = 0
    file.headers[1].address = 0x2000
    defect(file, .addressOverflow)
    file = good()
    file.headers.append(.programHeaders(UInt64.max))
    file.type = 3
    file.headers[0].address = 0
    file.headers[1].address = 0x2000
    defect(file, .addressOverflow)
}

@Test func positionIndependence() {
    var file = good()
    file.type = 3
    file.entry = 0x1000
    file.headers = [.load(0, 0, 0x1800), .load(0x2000, 0x2000, 0x200, 0x3000, flags: 6)]
    var p = loaded(file)
    #expect(p.isRelocatable && p.entry == 0x102_2000 && p.programHeaders == 0x102_1040)
    #expect(p.mappings[0].start == 0x102_1000 && p.breakStart == 0x102_6000)
    // A shared object with an address of its own stays there, as a program.
    file.headers = [.load(0, 0x20_0000, 0x1800)]
    p = loaded(file)
    #expect(!p.isRelocatable && p.entry == 0x1000 && p.firstPage == 0x20_0000)
    // As an interpreter it is moved all the same, and nothing but its segments is looked at.
    file.headers += [.interpreter(0, 1), .interpreter(0, 1), .stack(flags: 1), .note(0, 0x5000)]
    file.headers[0].alignment = 0x3001
    file.osABI = 0
    p = loaded(file, role: .interpreter)
    #expect(p.isRelocatable && p.entry == 0x102_2000 && p.firstPage == 0x122_1000)
    #expect(p.abi == nil && p.interpreter == nil && p.stackProtection == nil && p.mapSize == 0)
    // An interpreter that is an executable is not moved.
    file.type = 2
    #expect(!loaded(file, role: .interpreter).isRelocatable)
}

@Test func theInterpreter() {
    let path = Array("/libexec/ld-elf.so.1".utf8) + [0]
    var file = good()
    file.parts = [(0x200, path)]
    file.headers.append(.interpreter(0x200, UInt64(path.count)))
    #expect(loaded(file).interpreter == Array(path.dropLast()))
    // Padded with zeros, up to 4096 bytes. The path ends at the first.
    file.headers[3] = .interpreter(0x200, 4096)
    #expect(loaded(file).interpreter == Array(path.dropLast()))
    file.headers[3] = .interpreter(0x200, 4097)
    defect(file, .interpreterSize)
    file.headers[3] = .interpreter(0x200, 1)
    defect(file, .interpreterSize)
    file.headers[3] = .interpreter(0x200, UInt64(path.count - 1))
    defect(file, .interpreterUnterminated)
    // Beyond the page, no zero need end it.
    file.headers[3] = .interpreter(0x2800, UInt64(path.count - 1))
    file.parts = [(0x2800, path)]
    #expect(loaded(file).interpreter == Array(path.dropLast()))
    file.headers[3] = .interpreter(0x2ff0, 0x11)
    defect(file, .interpreterOutsideFile)
    file.headers[3] = .interpreter(1 << 63, 8)
    defect(file, .negativeOffset)
    // In the page and beyond the end of a short file: zeros, so an empty path.
    var short = good()
    short.headers = [.interpreter(4000, 8)]
    short.size = 300
    #expect(loaded(short).interpreter == [])
    file.headers[3] = .interpreter(0x200, UInt64(path.count))
    file.parts = [(0x200, path)]
    file.headers.append(.interpreter(0x200, UInt64(path.count)))
    defect(file, .multipleInterpreters)
}

@Test func theStack() {
    var file = good()
    file.headers[2] = .stack(flags: 7, size: 0x12345)
    var p = loaded(file)
    #expect(p.stackProtection == 7 && p.stackSize == 0x12345)
    file.headers.removeLast()
    #expect(loaded(file).stackProtection == nil)
    for flags in [0, 1, 2, 4, 5, 3] as [UInt32] {
        file = good()
        file.headers[2] = .stack(flags: flags)
        defect(file, .stackProtection)
    }
    // The last one counts, and each is checked.
    file = good()
    file.headers += [.stack(flags: 7, size: 99)]
    p = loaded(file)
    #expect(p.stackProtection == 7 && p.stackSize == 99)
}

@Test func theProgramHeadersAddress() {
    var file = good()
    file.headers.insert(.programHeaders(0x12_3456), at: 0)
    // A segment that holds the headers, after `PT_PHDR`, has the last word.
    #expect(loaded(file).programHeaders == 0x20_0040)
    file = good()
    file.headers.append(.programHeaders(0x12_3456))
    #expect(loaded(file).programHeaders == 0x12_3456)
}

/// A program with notes, none of FreeBSD's header marks, and an interpreter if a path is given.
private func branded(_ notes: [[UInt8]], at offsets: [Int] = [0x300, 0x400, 0x500], osABI: UInt8 = 0,
                     path: String? = nil, _ machine: UInt16 = 62) -> File {
    var file = good()
    file.machine = machine
    file.osABI = osABI
    for (bytes, at) in zip(notes, offsets) {
        file.headers.append(.note(UInt64(at), UInt64(bytes.count)))
        file.parts.append((at, bytes))
    }
    if let path {
        file.headers.append(.interpreter(0x700, UInt64(path.utf8.count + 1)))
        file.parts.append((0x700, Array(path.utf8) + [0]))
    }
    return file
}

@Test func theBrand() {
    var p = loaded(branded([abiNote(1_600_001)]))
    #expect(p.abi == .freebsd && p.release == 1_600_001 && p.featureControl == nil)
    // Several notes in one segment, and the feature control in another or in the same.
    p = loaded(branded([note("Xen", 1, [1, 2, 3]) + abiNote() + featureNote(0x41)]))
    #expect(p.release == 1_500_000 && p.featureControl == 0x41)
    p = loaded(branded([featureNote(1), abiNote()]))
    #expect(p.release == 1_500_000 && p.featureControl == 1)
    // Without the ABI's note the feature control is not read.
    p = loaded(branded([featureNote(1)], osABI: 9))
    #expect(p.release == 0 && p.featureControl == nil)
    // An interpreter's path that is nobody's does not take the note's brand away.
    p = loaded(branded([abiNote()], path: "/usr/local/ld"))
    #expect(p.abi == .freebsd && p.release == 1_500_000)

    defect(branded([]), .unknownBrand)
    var old = branded([])
    old.parts = [(8, Array("FreeBSD\u{0}".utf8))]
    #expect(loaded(old).abi == .freebsd)
    #expect(loaded(branded([], path: "/libexec/ld-elf.so.1")).abi == .freebsd)
    #expect(loaded(branded([], path: "/usr/libexec/ld-elf.so.1")).abi == .freebsd)
    defect(branded([], path: "/usr/libexec/ld-elf.so.1", 183), .unknownBrand, .arm64)
    #expect(loaded(branded([], path: "/libexec/ld-elf.so.1", 243), .riscv64).abi == .freebsd)
    defect(branded([], path: "/libexec/ld-elf.so.10"), .unknownBrand)

    // Wrong name, size or type: not the note. A note that runs past the segment's end.
    for bad in [note("FreeBSE", 1, little(1, 4)), note("FreeBSD", 2, little(1, 4)), note("FreeBSD", 1, little(1, 8)),
                Array(abiNote().dropLast()), Array(abiNote().prefix(11)), note("x", 1, [], nameSize: .max) + abiNote(),
                note("x", 1, [], size: .max - 1) + abiNote()] {
        defect(branded([bad]), .unknownBrand)
    }
    // Beyond the page the segment is read.
    p = loaded(branded([abiNote(), featureNote(8)], at: [0x2100, 0x2200]))
    #expect(p.release == 1_500_000 && p.featureControl == 8)
    // At an odd place: refused in the page, and read into a buffer beyond it.
    defect(branded([abiNote()], at: [0x302]), .unknownBrand)
    #expect(loaded(branded([abiNote()], at: [0x2102])).release == 1_500_000)
    // Over a page of notes, and notes that are not in the file: passed over without an error.
    var file = branded([abiNote()], osABI: 9)
    file.headers[3].fileSize = 4097
    #expect(loaded(file).release == 0)
    file.headers[3] = .note(0x10_0000, 0x20)
    #expect(loaded(file).release == 0)
    file.headers[3] = .note(1 << 63, 0x20)
    #expect(loaded(file).release == 0)
}

@Test func theKFreeBSDBrand() {
    var p = loaded(branded([gnuNote([3, 1, 2, 3])]))
    #expect(p.abi == .kfreebsd && p.release == 102_003)
    // Linux's own tag says another system.
    defect(branded([gnuNote([0, 3, 2, 0])]), .unknownBrand)
    // The first such note of a segment decides for it. Another segment may hold another.
    defect(branded([gnuNote([0, 3, 2, 0]) + gnuNote([3, 1, 2, 3])]), .unknownBrand)
    p = loaded(branded([gnuNote([0, 3, 2, 0]), gnuNote([3, 1, 2, 3]) + featureNote(2)]))
    #expect(p.abi == .kfreebsd && p.featureControl == 2)
    // FreeBSD's note goes first, and amd64 alone knows the other.
    p = loaded(branded([gnuNote([3, 1, 2, 3]), abiNote()]))
    #expect(p.abi == .freebsd)
    defect(branded([gnuNote([3, 1, 2, 3])], 183), .unknownBrand, .arm64)
}

@Test func aShortBufferIsAnError() {
    var file = good()
    file.headerOffset = 0x2000
    let bytes = file.bytes
    let page = Array(bytes.prefix(4096))
    func attempt() throws(ElfError) {
        let header = try ElfHeader(page: page.span.bytes, for: .amd64)
        let table = [UInt8](repeating: 0, count: header.programHeaderBytes - 1)
        _ = try ElfImage(header, page: page.span.bytes, table: table.span.bytes, fileSize: UInt64(bytes.count),
                         role: .program)
    }
    #expect(throws: ElfError.shortBuffer) { try attempt() }
    #expect(ElfError.shortBuffer.errno == .EIO)
}

/// A read of notes that fails is no error.
@Test func aFailedReadOfNotes() throws {
    let file = branded([abiNote()], at: [0x2100], osABI: 9).bytes
    let page = Array(file.prefix(4096))
    let header = try ElfHeader(page: page.span.bytes, for: .amd64)
    let empty: [UInt8] = []
    let image = try ElfImage(header, page: page.span.bytes, table: empty.span.bytes, fileSize: UInt64(file.count),
                             role: .program)
    var search = ElfNoteSearch()
    var reads = 0
    while search.next(image) != nil {
        search.give(nil, image)
        reads += 1
    }
    let release = try search.brand(image, path: empty.span.bytes).release
    #expect(reads == 2 && release == 0)
}
