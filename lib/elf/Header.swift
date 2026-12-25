// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// The ELF header, as `__elfN(check_header)` and the start of `exec_elf64_imgact` and of
// `load_interp_file` check it (FreeBSD's sys/kern/imgact_elf.c). The parser takes no memory
// and trusts nothing: every defect is an `ElfError`.

/// Stock reads one page of a file to look at it. What is beyond the file's end is zero.
let pageBytes: UInt64 = 4096
/// `kern.elf64.phnums`.
let mostHeaders = 128
let headerEntry = 56

/// The ISA that a program is wanted for.
public enum ElfMachine: Equatable, BitwiseCopyable, Sendable {
    case amd64, arm64, riscv64

    /// `e_machine`.
    var number: UInt16 {
        switch self {
        case .amd64: 62
        case .arm64: 183
        case .riscv64: 243
        }
    }

    /// Where a position-independent program goes without randomisation: `kern.elf64.pie_base`.
    public var pieBase: UInt64 { self == .amd64 ? 0x0102_1000 : 0x10_0000 }

    /// The largest alignment a segment may ask for: the largest page that the machine maps,
    /// and at least 4 MiB. That is 1 GiB on amd64 (on a CPU with such pages) and on arm64,
    /// and 4 MiB on riscv64.
    public var maximumAlignment: UInt64 { self == .riscv64 ? 1 << 22 : 1 << 30 }
}

/// Bytes of a file.
public struct ElfFileRange: Equatable, BitwiseCopyable, Sendable {
    public let offset: UInt64
    public let length: Int
    public init(offset: UInt64, length: Int) {
        self.offset = offset
        self.length = length
    }
}

/// Zero beyond the end, as the rest of the page is.
@inline(__always) func byte(_ bytes: RawSpan, _ at: Int) -> UInt8 {
    at >= 0 && at < bytes.byteCount ? bytes.load(fromByteOffset: at, as: UInt8.self) : 0
}

/// Little-endian, which all three ISAs are.
func half(_ bytes: RawSpan, _ at: Int) -> UInt16 { UInt16(byte(bytes, at)) | UInt16(byte(bytes, at + 1)) << 8 }
func word(_ bytes: RawSpan, _ at: Int) -> UInt32 { UInt32(half(bytes, at)) | UInt32(half(bytes, at + 2)) << 16 }
func long(_ bytes: RawSpan, _ at: Int) -> UInt64 { UInt64(word(bytes, at)) | UInt64(word(bytes, at + 4)) << 32 }

/// Whether `offset` and `length` are in the first page: `__elfN(phdr_in_zero_page)` and its
/// likes in `get_interp` and `parse_notes`. No sum that could wrap.
func isInPage(_ offset: UInt64, _ length: UInt64) -> Bool { offset <= pageBytes && length <= pageBytes - offset }

/// An ELF header that has passed stock's checks.
public struct ElfHeader: Equatable, BitwiseCopyable, Sendable {
    public let machine: ElfMachine
    /// `ET_DYN`, not `ET_EXEC`.
    public let isShared: Bool
    /// `e_entry`, before the program is moved.
    public let entry: UInt64
    public let programHeaderOffset: UInt64
    public let programHeaderCount: Int
    /// `e_flags`, for `AT_EHDRFLAGS`.
    public let flags: UInt32
    public let osABI: UInt8
    /// "FreeBSD" at byte 8, as FreeBSD 3 marked its programs.
    public let hasOldBrand: Bool

    /// `page` is the file's first page, or as much of it as the file has.
    public init(page: RawSpan, for machine: ElfMachine) throws(ElfError) {
        if word(page, 0) != 0x464c_457f { throw .magic }
        // `ELFCLASS64`, `ELFDATA2LSB`, `EV_CURRENT`.
        if byte(page, 4) != 2 || byte(page, 5) != 1 || byte(page, 6) != 1 { throw .identification }
        if half(page, 54) != UInt16(headerEntry) { throw .headerSize }
        if word(page, 20) != 1 { throw .version }
        if half(page, 18) != machine.number { throw .machine }
        let kind = half(page, 16)
        if kind != 2 && kind != 3 { throw .type }
        let offset = long(page, 32)
        let count = Int(half(page, 56))
        if offset.addingReportingOverflow(UInt64(count * headerEntry)).overflow { throw .headersWrap }
        if count > mostHeaders { throw .tooManyHeaders }
        self.machine = machine
        isShared = kind == 3
        entry = long(page, 24)
        programHeaderOffset = offset
        programHeaderCount = count
        flags = word(page, 48)
        osABI = byte(page, 7)
        hasOldBrand = long(page, 8) == 0x0044_5342_6565_7246
    }

    public var programHeaderBytes: Int { programHeaderCount * headerEntry }

    /// Nil when stock takes the program headers from the first page. It does that only if they
    /// are all in it, at a multiple of 8. Otherwise it reads them from the file, and so must
    /// the caller.
    public var programHeadersToRead: ElfFileRange? {
        if isInPage(programHeaderOffset, UInt64(programHeaderBytes)) && programHeaderOffset % 8 == 0 { return nil }
        if programHeaderCount == 0 { return nil }
        return ElfFileRange(offset: programHeaderOffset, length: programHeaderBytes)
    }
}
