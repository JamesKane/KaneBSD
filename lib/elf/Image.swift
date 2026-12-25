// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// What the program headers say, as `exec_elf64_imgact`, `load_interp_file`,
// `elf64_load_section` and `elf64_enforce_limits` of FreeBSD's sys/kern/imgact_elf.c take
// them. Nothing is kept of a segment: up to 128 of them would be much for a kernel stack.
// Each is worked out from the headers when it is asked for.

/// The program that `execve` was asked for, or the interpreter that it names. Stock looks at
/// much less of an interpreter's headers: its segments, and nothing else.
public enum ElfRole: Equatable, BitwiseCopyable, Sendable { case program, interpreter }

/// What a program may do with a part of itself. The bits are FreeBSD's `PROT_*`.
public struct ElfProtection: BitFlags {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static var read: ElfProtection { ElfProtection(rawValue: 1) }
    public static var write: ElfProtection { ElfProtection(rawValue: 2) }
    public static var execute: ElfProtection { ElfProtection(rawValue: 4) }

    /// `__elfN(trans_prot)`: `PF_X` is 1, `PF_W` 2 and `PF_R` 4.
    init(flags: UInt32) {
        rawValue = UInt8(truncatingIfNeeded: (flags & 4) >> 2 | (flags & 2) | (flags & 1) << 2)
    }
}

/// Where the interpreter's path is.
public enum ElfInterpreter: Equatable, Sendable {
    /// Its bytes in the first page, without the zero after them.
    case page(Range<Int>)
    /// To be read from the file. `ElfImage.pathLength` says how much of it is the path.
    case read(ElfFileRange)
}

/// `PT_GNU_STACK`.
public struct ElfStack: Equatable, BitwiseCopyable, Sendable {
    public let protection: ElfProtection
    /// The size that is asked for, 0 for none.
    public let size: UInt64
}

/// A part of whole pages that is mapped from the file.
public struct ElfFileMapping: Equatable, BitwiseCopyable, Sendable {
    public let address: UInt64
    public let offset: UInt64
    public let length: UInt64
}

/// A loadable segment: what the header says of it, moved by the program's base, and what
/// stock maps for it. All that is mapped has the segment's protection.
public struct ElfSegment: Equatable, BitwiseCopyable, Sendable {
    public let protection: ElfProtection
    public let address: UInt64
    public let memorySize: UInt64
    public let fileOffset: UInt64
    public let fileSize: UInt64
    public let alignment: UInt64
    /// The file's pages, mapped private. Its length may be 0.
    public let file: ElfFileMapping
    /// Pages of zeros after them. Their length may be 0.
    public let zeroAddress: UInt64
    public let zeroLength: UInt64
    /// Bytes of the file that are written at `zeroAddress`: the last, partial page of the
    /// segment's bytes. Their count may be 0.
    public let copyOffset: UInt64
    public let copyLength: UInt64
}

/// The whole of a loaded program.
public struct ElfLayout: Equatable, BitwiseCopyable, Sendable {
    public var entry: UInt64 = 0
    /// For `AT_PHDR`. Where no header says it, stock gives the program's base.
    public var programHeaders: UInt64 = 0
    /// The page of the first segment in the headers' order, which is `AT_BASE` for an
    /// interpreter. It need not be the lowest.
    public var firstPage: UInt64 = 0
    /// The lowest page of any segment, and the end of the highest.
    public var start: UInt64 = 0
    public var end: UInt64 = 0
    /// As stock reckons them for its limits: the largest segment that runs is the text, and
    /// the last of the others is the data.
    public var textAddress: UInt64 = 0
    public var textSize: UInt64 = 0
    public var dataAddress: UInt64 = 0
    public var dataSize: UInt64 = 0
    /// The segments' pages together, for `RLIMIT_VMEM`.
    public var totalSize: UInt64 = 0
    /// Where the break begins: the end of the data.
    public var breakStart: UInt64 = 0
}

private let pageMask: UInt64 = 4095

private func pageDown(_ value: UInt64) -> UInt64 { value & ~pageMask }
private func sum(_ a: UInt64, _ b: UInt64) throws(ElfError) -> UInt64 {
    let (result, overflow) = a.addingReportingOverflow(b)
    if overflow { throw .addressOverflow }
    return result
}
private func pageUp(_ value: UInt64) throws(ElfError) -> UInt64 { pageDown(try sum(value, pageMask)) }

/// One program header.
struct ProgramHeader {
    let type: UInt32, flags: UInt32
    let offset: UInt64, address: UInt64, fileSize: UInt64, memorySize: UInt64, alignment: UInt64

    static var load: UInt32 { 1 }
    static var interpreter: UInt32 { 3 }
    static var note: UInt32 { 4 }
    static var programHeaders: UInt32 { 6 }
    static var gnuStack: UInt32 { 0x6474_e551 }
}

/// An executable whose headers stock accepts. It borrows the first page, and the program
/// headers where they were read from the file.
public struct ElfImage: ~Copyable, ~Escapable {
    public let header: ElfHeader
    public let role: ElfRole
    public let fileSize: UInt64
    let page: RawSpan
    /// Empty when the headers are in the page.
    private let table: RawSpan
    /// The sum of the segments' sizes in memory, which stock holds against the room there is.
    public private(set) var mapSize: UInt64 = 0
    /// The largest alignment of a segment, at least a page: a random base is a multiple of it.
    public private(set) var alignment: UInt64 = pageBytes
    public private(set) var interpreter: ElfInterpreter? = nil
    public private(set) var stack: ElfStack? = nil
    /// Whether the program goes to a base of the caller's choice: `ElfMachine.pieBase` or a
    /// random one. Otherwise the base is 0.
    public private(set) var isRelocatable = false
    /// Of `AT_PHDR`, before the program is moved. Nil: it wrapped.
    private var programHeaderAddress: UInt64? = 0

    /// `table` is the bytes of `header.programHeadersToRead`, and empty when that is nil.
    /// `maximumAlignment` is for a machine whose largest page is not the usual one.
    @_lifetime(copy page, copy table)
    public init(_ header: ElfHeader, page: RawSpan, table: RawSpan, fileSize: UInt64, role: ElfRole,
                maximumAlignment: UInt64? = nil) throws(ElfError) {
        self.header = header
        self.page = page
        self.table = table
        self.fileSize = fileSize
        self.role = role
        if let wanted = header.programHeadersToRead {
            // `vn_rdwr` of the headers: a short read is `EIO`.
            if wanted.offset > UInt64(Int64.max) { throw .negativeOffset }
            if wanted.offset > fileSize || UInt64(wanted.length) > fileSize - wanted.offset { throw .headersOutsideFile }
            if table.byteCount < wanted.length { throw .shortBuffer }
        }
        try scan(maximumAlignment ?? header.machine.maximumAlignment)
    }

    func programHeader(_ index: Int) -> ProgramHeader {
        let isRead = header.programHeadersToRead != nil
        // In the page it cannot wrap: it is all within the first 4096 bytes.
        let at = index * headerEntry + (isRead ? 0 : Int(truncatingIfNeeded: header.programHeaderOffset))
        let bytes = isRead ? table : page
        return ProgramHeader(type: word(bytes, at), flags: word(bytes, at + 4), offset: long(bytes, at + 8),
                             address: long(bytes, at + 16), fileSize: long(bytes, at + 32),
                             memorySize: long(bytes, at + 40), alignment: long(bytes, at + 48))
    }

    /// The loop over the headers in `exec_elf64_imgact`, in its order.
    @_lifetime(self: copy self)
    private mutating func scan(_ maximumAlignment: UInt64) throws(ElfError) {
        var firstAddress: UInt64 = 0
        var hasLoad = false
        let headersEnd = header.programHeaderOffset &+ UInt64(header.programHeaderBytes)
        for index in 0..<header.programHeaderCount {
            let entry = programHeader(index)
            switch entry.type {
            case ProgramHeader.load:
                // Also one without any bytes in memory counts here.
                if !hasLoad { firstAddress = entry.address }
                hasLoad = true
                if role == .interpreter { break }
                // Zero passes, as in stock's `powerof2`.
                if entry.alignment & (entry.alignment &- 1) != 0 || entry.alignment > maximumAlignment {
                    throw .alignment
                }
                alignment = max(alignment, entry.alignment)
                let (size, overflow) = mapSize.addingReportingOverflow(entry.memorySize)
                if overflow { throw .mapSizeOverflow }
                mapSize = size
                // A static program often has no `PT_PHDR`.
                if entry.offset == 0 && headersEnd <= entry.fileSize {
                    let (address, wrapped) = entry.address.addingReportingOverflow(header.programHeaderOffset)
                    programHeaderAddress = wrapped ? nil : address
                }
            case ProgramHeader.interpreter where role == .program:
                if interpreter != nil { throw .multipleInterpreters }
                interpreter = try findInterpreter(entry)
            case ProgramHeader.gnuStack where role == .program:
                let protection = ElfProtection(flags: entry.flags)
                if !protection.contains(.read | .write) { throw .stackProtection }
                stack = ElfStack(protection: protection, size: entry.memorySize)
            case ProgramHeader.programHeaders where role == .program:
                programHeaderAddress = entry.address
            default:
                break
            }
        }
        // An interpreter that is a shared object is moved wherever its first address is.
        // A program only if that is 0.
        isRelocatable = header.isShared && (role == .interpreter || firstAddress == 0)
    }

    /// `__elfN(get_interp)`.
    private func findInterpreter(_ entry: ProgramHeader) throws(ElfError) -> ElfInterpreter {
        if entry.fileSize < 2 || entry.fileSize > 4096 { throw .interpreterSize }
        let length = Int(entry.fileSize)
        if !isInPage(entry.offset, entry.fileSize) {
            // Read from the file. No zero need end it there.
            if entry.offset > UInt64(Int64.max) { throw .negativeOffset }
            if entry.offset > fileSize || entry.fileSize > fileSize - entry.offset { throw .interpreterOutsideFile }
            return .read(ElfFileRange(offset: entry.offset, length: length))
        }
        let start = Int(entry.offset)
        if byte(page, start + length - 1) != 0 { throw .interpreterUnterminated }
        var end = start
        while byte(page, end) != 0 { end += 1 }
        // What is beyond the page's bytes is zero, so a path that is not empty is within them.
        return .page(end > start ? start..<end : 0..<0)
    }

    /// Of a path that was read from the file: the bytes before the first zero.
    public static func pathLength(_ bytes: RawSpan) -> Int {
        var length = 0
        while length < bytes.byteCount && byte(bytes, length) != 0 { length += 1 }
        return length
    }

    /// The segment of header `index`, moved by `base`, or nil if that header loads nothing.
    /// `load` has checked them all against one another.
    public func segment(at index: Int, base: UInt64) throws(ElfError) -> ElfSegment? {
        guard let segment = try place(index, base) else { return nil }
        if segment.copyLength != 0 && !segment.protection.contains(.write) { throw .unwritableTail }
        return segment
    }

    /// `elf64_load_section`: what is mapped for a segment.
    private func place(_ index: Int, _ base: UInt64) throws(ElfError) -> ElfSegment? {
        if index < 0 || index >= header.programHeaderCount { return nil }
        let entry = programHeader(index)
        if entry.type != ProgramHeader.load || entry.memorySize == 0 { return nil }
        let size = entry.fileSize
        if size != 0 && (entry.offset > fileSize || size > fileSize - entry.offset) { throw .truncated }
        if size > entry.memorySize { throw .fileLargerThanMemory }
        let address = try sum(entry.address, base)
        let end = try sum(address, entry.memorySize)
        // Stock takes the page of the offset and the page of the address each for itself. Where
        // the two are not at the same place in their pages, the bytes land elsewhere than the
        // header says, and stock says nothing.
        let mapAddress = pageDown(address)
        var fileMapping = ElfFileMapping(address: mapAddress, offset: 0, length: 0)
        if size != 0 {
            let from = pageDown(entry.offset)
            // At most the file's size, so no wrap, unless the file is as large as that.
            let past = entry.offset + size
            let to = entry.memorySize > size ? pageDown(past) : try pageUp(past)
            fileMapping = ElfFileMapping(address: mapAddress, offset: from, length: to - from)
            _ = try sum(mapAddress, to - from)
        }
        var zeroAddress: UInt64 = 0, zeroLength: UInt64 = 0, copyOffset: UInt64 = 0, copyLength: UInt64 = 0
        if fileMapping.length == 0 || entry.memorySize != size {
            zeroAddress = pageDown(address + size)
            zeroLength = try pageUp(end) - zeroAddress
            if size != 0 {
                copyOffset = pageDown(entry.offset + size)
                copyLength = entry.offset + size - copyOffset
            }
        }
        return ElfSegment(protection: ElfProtection(flags: entry.flags), address: address, memorySize: entry.memorySize,
                          fileOffset: entry.offset, fileSize: size, alignment: entry.alignment, file: fileMapping,
                          zeroAddress: zeroAddress, zeroLength: zeroLength, copyOffset: copyOffset,
                          copyLength: copyLength)
    }

    /// Whether two segments ask for one page. Stock maps each with `MAP_CHECK_EXCL`.
    private static func share(_ a: ElfSegment, _ b: ElfSegment) -> Bool {
        func meet(_ first: UInt64, _ count: UInt64, _ second: UInt64, _ other: UInt64) -> Bool {
            // Neither end wraps: `place` has added them up.
            count != 0 && other != 0 && first < second + other && second < first + count
        }
        return meet(a.file.address, a.file.length, b.file.address, b.file.length)
            || meet(a.file.address, a.file.length, b.zeroAddress, b.zeroLength)
            || meet(a.zeroAddress, a.zeroLength, b.file.address, b.file.length)
            || meet(a.zeroAddress, a.zeroLength, b.zeroAddress, b.zeroLength)
    }

    /// Everything that stock finds wrong while it maps the segments, in its order, and then
    /// what it works out of them. `base` is 0 unless `isRelocatable`.
    ///
    /// Segments may be in any order. One without bytes in memory is passed over. Addresses
    /// that a program may not have at all are for the caller, whose map refuses them.
    public func load(base: UInt64) throws(ElfError) -> ElfLayout {
        var layout = ElfLayout()
        var isFirst = true
        for index in 0..<header.programHeaderCount {
            guard let segment = try place(index, base) else { continue }
            // A segment's own two parts may meet too, when offset and address disagree.
            if segment.file.length != 0 && segment.zeroLength != 0
                && segment.file.address < segment.zeroAddress + segment.zeroLength
                && segment.zeroAddress < segment.file.address + segment.file.length {
                throw .overlap
            }
            for earlier in 0..<index {
                if let other = try place(earlier, base), Self.share(segment, other) { throw .overlap }
            }
            if segment.copyLength != 0 && !segment.protection.contains(.write) { throw .unwritableTail }

            // `elf64_enforce_limits`.
            let start = pageDown(segment.address)
            let size = try pageUp(segment.memorySize + (segment.address - start))
            let end = try sum(start, size)
            if segment.protection.contains(.execute) && layout.textSize < size {
                layout.textAddress = start
                layout.textSize = size
            } else {
                layout.dataAddress = start
                layout.dataSize = size
            }
            layout.totalSize = try sum(layout.totalSize, size)
            if isFirst {
                layout.firstPage = start
                layout.start = start
                isFirst = false
            }
            layout.start = min(layout.start, start)
            layout.end = max(layout.end, end)
        }
        if layout.dataAddress == 0 && layout.dataSize == 0 {
            layout.dataAddress = layout.textAddress
            layout.dataSize = layout.textSize
        }
        layout.breakStart = try sum(layout.dataAddress, layout.dataSize)
        layout.entry = try sum(header.entry, base)
        guard let headers = programHeaderAddress else { throw .addressOverflow }
        layout.programHeaders = try sum(headers, base)
        return layout
    }
}
