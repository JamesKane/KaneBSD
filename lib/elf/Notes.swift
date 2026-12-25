// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// Which ABI a program is for: `__elfN(get_brandinfo)`, `check_note` and `parse_notes` of
// FreeBSD's sys/kern/imgact_elf.c, with the brands that its elf_machdep.c files register
// for 64-bit FreeBSD programs. The Linux brands are not here: they are a module of their own.
//
// The notes may be anywhere in the file, so the search stops where it needs bytes that the
// caller has to read.

public enum ElfABI: Equatable, BitwiseCopyable, Sendable {
    case freebsd
    /// Debian's GNU/kFreeBSD, on amd64 only.
    case kfreebsd
}

public struct ElfBrand: Equatable, BitwiseCopyable, Sendable {
    public let abi: ElfABI
    /// The `__FreeBSD_version` that the program was built for, 0 where no note says it.
    public let release: Int32
    /// `NT_FREEBSD_FEATURE_CTL`, nil without the note. Stock reads it only next to an ABI note.
    public let featureControl: UInt32?
}

/// The note that is looked for. The names are "FreeBSD" and "GNU", each with its zero.
private struct Wanted {
    let name: UInt64
    let nameSize: UInt32
    let descriptionSize: UInt32
    let type: UInt32

    static var freebsd: Wanted { Wanted(name: 0x0044_5342_6565_7246, nameSize: 8, descriptionSize: 4, type: 1) }
    static var gnu: Wanted { Wanted(name: 0x0055_4e47, nameSize: 4, descriptionSize: 16, type: 1) }
    static var featureControl: Wanted { Wanted(name: 0x0044_5342_6565_7246, nameSize: 8, descriptionSize: 4, type: 4) }
}

/// The note that is wanted, in `bytes[start..<end]`: where its description begins.
private func find(_ wanted: Wanted, _ bytes: RawSpan, _ start: Int, _ end: Int) -> Int? {
    var at = start
    while at < end {
        // By the place in the page, or in a buffer of its own: a segment at an odd offset is
        // refused in the first page and read beyond it.
        if at % 4 != 0 || end - at < 12 { return nil }
        let nameSize = word(bytes, at), descriptionSize = word(bytes, at + 4)
        if nameSize == wanted.nameSize && descriptionSize == wanted.descriptionSize && word(bytes, at + 8) == wanted.type {
            let name = at + 12
            let description = name + Int(wanted.nameSize)
            if description + Int(wanted.descriptionSize) <= end
                && (wanted.nameSize == 8 ? long(bytes, name) : UInt64(word(bytes, name))) == wanted.name {
                return description
            }
        }
        // Stock rounds in 32 bits, and goes on from a wrapped size. That is an overflow, and
        // ends the notes here.
        if nameSize > UInt32.max - 3 || descriptionSize > UInt32.max - 3 { return nil }
        at += 12 + Int((nameSize + 3) & ~3) + Int((descriptionSize + 3) & ~3)
    }
    return nil
}

/// The search for a program's brand. Ask `next` for bytes and `give` them until it says nil,
/// then ask for the `brand`. All with the same image, which is a `program`.
public struct ElfNoteSearch: BitwiseCopyable, Sendable {
    private enum Stage: Equatable, BitwiseCopyable, Sendable { case freebsd, gnu, featureControl, over }
    private var stage = Stage.freebsd
    private var index = 0
    private var abi: ElfABI? = nil
    private var release: Int32 = 0
    private var featureControl: UInt32? = nil

    public init() {}

    /// The bytes that are needed next, which are all within the file. Nil: the search is over.
    public mutating func next(_ image: borrowing ElfImage) -> ElfFileRange? {
        while stage != .over {
            if index >= image.header.programHeaderCount {
                advance(image)
                continue
            }
            let entry = image.programHeader(index)
            // Stock passes over notes of more than a page.
            if entry.type != ProgramHeader.note || entry.fileSize > pageBytes {
                index += 1
            } else if isInPage(entry.offset, entry.fileSize) {
                look(image.page, Int(entry.offset), Int(entry.offset + entry.fileSize), image)
            } else if entry.offset > UInt64(Int64.max) || entry.offset > image.fileSize
                || entry.fileSize > image.fileSize - entry.offset || entry.fileSize == 0 {
                // A read that fails is no error: stock goes on without the segment.
                index += 1
            } else {
                return ElfFileRange(offset: entry.offset, length: Int(entry.fileSize))
            }
        }
        return nil
    }

    /// The bytes that `next` asked for, or nil if reading them failed.
    public mutating func give(_ bytes: RawSpan?, _ image: borrowing ElfImage) {
        guard stage != .over, index < image.header.programHeaderCount else { return }
        let entry = image.programHeader(index)
        if entry.type != ProgramHeader.note || entry.fileSize > pageBytes || isInPage(entry.offset, entry.fileSize) {
            return
        }
        if let bytes, bytes.byteCount >= Int(entry.fileSize) {
            look(bytes, 0, Int(entry.fileSize), image)
        } else {
            index += 1
        }
    }

    /// Looks through one segment of notes.
    private mutating func look(_ bytes: RawSpan, _ start: Int, _ end: Int, _ image: borrowing ElfImage) {
        index += 1
        switch stage {
        case .freebsd:
            if let at = find(.freebsd, bytes, start, end) {
                found(.freebsd, Int32(bitPattern: word(bytes, at)))
            }
        case .gnu:
            // `kfreebsd_trans_osrel`: the first such note decides for its segment.
            if let at = find(.gnu, bytes, start, end), word(bytes, at) == 3 {
                let version = word(bytes, at + 4) &* 100_000 &+ word(bytes, at + 8) &* 1000 &+ word(bytes, at + 12)
                found(.kfreebsd, Int32(bitPattern: version))
            }
        case .featureControl:
            if let at = find(.featureControl, bytes, start, end) {
                featureControl = word(bytes, at)
                stage = .over
            }
        case .over:
            break
        }
    }

    /// The ABI's note is there. The feature control is looked for from the first header.
    private mutating func found(_ abi: ElfABI, _ release: Int32) {
        self.abi = abi
        self.release = release
        stage = .featureControl
        index = 0
    }

    /// After the last header.
    private mutating func advance(_ image: borrowing ElfImage) {
        index = 0
        stage = stage == .freebsd && image.header.machine == .amd64 ? .gnu : .over
    }

    /// What the program is taken for. `path` is the interpreter's, without its zero, and is
    /// not looked at when `image.interpreter` is nil.
    public func brand(_ image: borrowing ElfImage, path: RawSpan) throws(ElfError) -> ElfBrand {
        if let abi { return ElfBrand(abi: abi, release: release, featureControl: featureControl) }
        // `ELFOSABI_FREEBSD`, or the mark of FreeBSD 3. Then the interpreter's path.
        if image.header.osABI == 9 || image.header.hasOldBrand
            || image.interpreter != nil && (isPath(path, "/libexec/ld-elf.so.1")
                || image.header.machine == .amd64 && isPath(path, "/usr/libexec/ld-elf.so.1")) {
            return ElfBrand(abi: .freebsd, release: 0, featureControl: nil)
        }
        throw .unknownBrand
    }
}

private func isPath(_ path: RawSpan, _ expected: StaticString) -> Bool {
    let bytes = expected.bytes
    if path.byteCount != bytes.byteCount { return false }
    for index in 0..<bytes.byteCount where byte(path, index) != byte(bytes, index) { return false }
    return true
}
