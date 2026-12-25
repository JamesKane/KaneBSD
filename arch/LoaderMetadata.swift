// SPDX-License-Identifier: BSD-2-Clause
import ArchC
import KernelFoundation

/// The list that FreeBSD's loader leaves in memory: one group of records for each file it
/// loaded, the kernel first. sys/linker.h and each port's metadata.h define it.
@safe public struct LoaderMetadata {
    private let start: UnsafeRawPointer?
    /// What to add to an address in the list, to read there.
    private let shift: UInt64
    /// A list longer than this is damaged. The loader's own is a few kilobytes.
    private static var limit: Int { 1 << 20 }

    /// The loader's memory must not have been reused, and must be mapped as it was at the start.
    @unsafe public init(of handoff: Handoff) {
        // The amd64 loader takes KERNBASE off the addresses in the list, as off the two it
        // passes to the kernel (entry.S).
        #if arch(x86_64)
        shift = 0xffff_ffff_8000_0000
        #else
        shift = 0
        #endif
        // Sound: the caller vouches for the memory at that address.
        unsafe start = UnsafeRawPointer(bitPattern: UInt(handoff.metadata))
    }

    /// The same list once the loader's mappings are gone: `imageAt` is where the first byte
    /// of the image can be read now, with all that the loader put after it.
    @unsafe public init(of handoff: Handoff, imageAt: UInt64) {
        // What a linked address is now at.
        let moved = imageAt &- kernel_image_start()
        #if arch(x86_64)
        shift = 0xffff_ffff_8000_0000 &+ moved
        #else
        shift = moved
        #endif
        // Sound: the caller vouches for the memory at that address.
        unsafe start = UnsafeRawPointer(bitPattern: UInt(handoff.metadata &+ moved))
    }

    private struct Record {
        var type: UInt64
        var offset: Int
        var size: Int
    }

    /// Calls `body` for each record, until the end of the list. False when it has no end.
    private func forEach(_ body: (Record) -> Void) -> Bool {
        var offset = 0
        while offset < Self.limit {
            let type = load(UInt32.self, at: offset)
            if type == UInt32(LoaderRecord.MODINFO_END) { return true }
            let size = Int(load(UInt32.self, at: offset + 4))
            body(Record(type: UInt64(type), offset: offset + 8, size: size))
            offset += 8 + (size + 7) & ~7
        }
        return false
    }

    private func load<T: BitwiseCopyable>(_ type: T.Type, at offset: Int) -> T {
        // Sound: `forEach` stays within the list, whose memory `init`'s caller vouches for.
        unsafe start!.loadUnaligned(fromByteOffset: offset, as: type)
    }

    /// The loader's memory at an address that the list holds.
    private func bytes(at address: UInt64) -> UnsafeRawPointer? {
        // Sound: the list's addresses are of what the loader left, as `init`'s caller vouches.
        unsafe UnsafeRawPointer(bitPattern: UInt(address &+ shift))
    }

    /// The eight bytes of the metadata record `type`, or nil when there is none.
    private func metadata(_ type: UInt64) -> UInt64? {
        var found: UInt64?
        _ = forEach { record in
            if record.type == LoaderRecord.MODINFO_METADATA | type, record.size == 8 {
                found = load(UInt64.self, at: record.offset)
            }
        }
        return found
    }

    /// The value of `name` in the loader's environment, which `loader.conf` and the loader
    /// itself fill. Empty when it is not set.
    @_lifetime(borrow self)
    public borrowing func setting(_ name: StaticString) -> RawSpan {
        // Sound: only compared.
        guard unsafe start != nil else { return RawSpan() }
        let found = metadata(LoaderRecord.MODINFOMD_ENVP)
        // Sound: the environment is `name=value` strings, each with a zero byte at its end,
        // and one more zero byte after the last.
        guard let found, let environment = unsafe bytes(at: found) else { return RawSpan() }
        var offset = 0
        /// The next byte, which is then passed.
        func next() -> UInt8 {
            defer { offset += 1 }
            // Sound: the caller stops at the zero byte of a string, or of the environment.
            return unsafe environment.load(fromByteOffset: offset, as: UInt8.self)
        }
        /// Passes the bytes of `name` and an equals sign, when they are next.
        func takeName() -> Bool {
            for index in 0..<name.utf8CodeUnitCount {
                // Sound: a zero byte ends the match, so nothing past a string's end is read.
                guard unsafe environment.load(fromByteOffset: offset, as: UInt8.self) == name.utf8Start[index] else { return false }
                offset += 1
            }
            return next() == 0x3d
        }

        while offset < Self.limit {
            let first = offset
            if takeName() {
                let value = offset
                while next() != 0 { if offset >= Self.limit { return RawSpan() } }
                // Sound: those bytes are the value, in memory that the caller of `init`
                // vouches for.
                let span = unsafe RawSpan(_unsafeStart: environment + value, byteCount: offset - 1 - value)
                // Sound: it stays as long as this list is used.
                return unsafe _overrideLifetime(span, borrowing: self)
            }
            offset = first
            if next() == 0 { return RawSpan() }
            while next() != 0 {}
        }
        return RawSpan()
    }

    /// Whether the loader's environment has `name` set to `value`.
    public func isSet(_ name: StaticString, to value: StaticString) -> Bool {
        let found = setting(name)
        guard found.byteCount == value.utf8CodeUnitCount else { return false }
        for index in 0..<value.utf8CodeUnitCount {
            // Sound: a StaticString's pointer is to that many bytes.
            if unsafe found.unsafeLoad(fromByteOffset: index, as: UInt8.self) != value.utf8Start[index] { return false }
        }
        return true
    }

    /// The number that `name` is set to, after `prefix`: decimal, or "0x" and hexadecimal
    /// digits. Nil when it is not set to that.
    public func number(of name: StaticString, after prefix: StaticString = "") -> UInt64? {
        let text = setting(name)
        func byte(_ at: Int) -> UInt8 { at < text.byteCount ? text.load(fromByteOffset: at, as: UInt8.self) : 0 }
        for index in 0..<prefix.utf8CodeUnitCount {
            // Sound: a StaticString's pointer is to that many bytes.
            if unsafe byte(index) != prefix.utf8Start[index] { return nil }
        }
        var index = prefix.utf8CodeUnitCount
        var base: UInt64 = 10
        if byte(index) == 0x30, byte(index + 1) | 0x20 == 0x78 {
            base = 16
            index += 2
        }
        guard index < text.byteCount else { return nil }
        var value: UInt64 = 0
        while index < text.byteCount {
            let digit: UInt64
            switch byte(index) {
            case let character where character >= 0x30 && character <= 0x39: digit = UInt64(character - 0x30)
            case let character where character | 0x20 >= 0x61 && character | 0x20 <= 0x66: digit = UInt64(character | 0x20) - 0x61 + 10
            default: return nil
            }
            let (product, first) = value.multipliedReportingOverflow(by: base)
            let (sum, second) = product.addingReportingOverflow(digit)
            if digit >= base || first || second { return nil }
            value = sum
            index += 1
        }
        return value
    }

    /// Calls `body` with the descriptors of the EFI memory map, and how far apart they are.
    /// Nil when the loader left no map.
    public func withEfiMap<R: ~Copyable>(_ body: (Span<UInt8>, _ stride: Int) -> R) -> R? {
        // Sound: only compared.
        guard unsafe start != nil else { return nil }
        // MODINFOMD_EFI_MAP of each port's metadata.h, which are not imported.
        #if arch(x86_64)
        let wanted = LoaderRecord.MODINFO_METADATA | 0x1004
        #elseif arch(arm64)
        let wanted = LoaderRecord.MODINFO_METADATA | 0x1001
        #else
        let wanted = LoaderRecord.MODINFO_METADATA | 0x1002
        #endif
        var map: Record?
        _ = forEach { record in if record.type == wanted { map = record } }
        // struct efi_map_header: the size of the descriptors and of one, padded to 32 bytes.
        guard let map, map.size >= 32 else { return nil }
        let size = min(load(UInt64.self, at: map.offset), UInt64(map.size - 32))
        let stride = load(UInt64.self, at: map.offset + 8)
        guard stride <= UInt64(Self.limit) else { return nil }
        // Sound: inside the record, whose memory `init`'s caller vouches for.
        let descriptors = unsafe Span<UInt8>(
            _unsafeStart: (start! + map.offset + 32).assumingMemoryBound(to: UInt8.self), count: Int(size))
        return body(descriptors, Int(stride))
    }

    /// Where what the loader put after the image ends, as a linked address. Nil when it did
    /// not say.
    public func end(_ handoff: Handoff) -> UInt64? {
        if handoff.kernelEnd != 0 { return handoff.kernelEnd }
        // Sound: only compared.
        guard unsafe start != nil else { return nil }
        return metadata(LoaderRecord.MODINFOMD_KERNEND)
    }

    #if !arch(x86_64)
    /// The devicetree that the loader passed, where it put it. Empty when there is
    /// none, or what is there is not one.
    @_lifetime(borrow self)
    public borrowing func deviceTree() -> RawSpan {
        // Sound: only compared.
        guard unsafe start != nil else { return RawSpan() }
        // MODINFOMD_DTBP of the port's sys/include/metadata.h, which is not imported.
        #if arch(arm64)
        let wanted: UInt64 = 0x1002
        #else
        let wanted: UInt64 = 0x1001
        #endif
        // Sound: the loader left a devicetree at that address, or nothing.
        guard let address = metadata(wanted), address != 0, let tree = unsafe bytes(at: address) else { return RawSpan() }
        // Sound: a devicetree starts with its magic number and its size, both big-endian.
        let (magic, size) = unsafe (UInt32(bigEndian: tree.loadUnaligned(as: UInt32.self)),
                                    Int(UInt32(bigEndian: tree.loadUnaligned(fromByteOffset: 4, as: UInt32.self))))
        guard magic == 0xd00d_feed, size >= 40, size <= 2 << 20 else { return RawSpan() }
        // Sound: the header says that the tree has that many bytes.
        let span = unsafe RawSpan(_unsafeStart: tree, byteCount: size)
        // Sound: the loader's memory stays.
        return unsafe _overrideLifetime(span, borrowing: self)
    }
    #endif

    #if arch(riscv64)
    /// The hart that the loader ran on, as firmware told it. Nil when it did not.
    public func bootHart() -> HardwareId? {
        // Sound: only compared.
        guard unsafe start != nil else { return nil }
        // MODINFOMD_BOOT_HARTID of sys/riscv/include/metadata.h, which is not imported.
        let wanted = LoaderRecord.MODINFO_METADATA | 0x1004
        var hart = UInt64.max
        _ = forEach { record in
            if record.type == wanted, record.size == 8 { hart = load(UInt64.self, at: record.offset) }
        }
        // The loader writes all ones when firmware would not say.
        return hart == .max ? nil : HardwareId(hart)
    }
    #endif

    /// The first file of `type` that `loader.conf` had preloaded, such as with
    /// `x_load="YES"`, `x_type="..."`. Empty when there is none, or when what the list says of
    /// it is not within what the loader put after the image. For `init(of:imageAt:)`'s list,
    /// whose bytes are read through the direct map.
    @_lifetime(borrow self)
    public borrowing func preloaded(_ type: StaticString, _ handoff: Handoff) -> PreloadedFile {
        // Sound: only compared.
        guard unsafe start != nil else { return PreloadedFile(RawSpan(), Address(0)) }
        let (address, size) = preloadedRecords(type)
        guard let address, size > 0, let end = end(handoff) else { return PreloadedFile(RawSpan(), Address(0)) }
        // The list's address, as a linked one.
        #if arch(x86_64)
        let linked = address &+ 0xffff_ffff_8000_0000
        #else
        let linked = address
        #endif
        let image = kernel_image_start()
        guard linked >= image, linked < end, size <= end - linked, let bytes = unsafe bytes(at: address) else {
            return PreloadedFile(RawSpan(), Address(0))
        }
        // Sound: the loader put that many bytes there, within what it loaded.
        let span = unsafe RawSpan(_unsafeStart: bytes, byteCount: Int(size))
        // Sound: it stays until whoever releases the file's pages, who has it from here.
        let held = unsafe _overrideLifetime(span, borrowing: self)
        return PreloadedFile(held, Address(handoff.imagePhysical.rawValue &+ (linked &- image)))
    }

    /// The address and size that the list has for the first file of `type`.
    private func preloadedRecords(_ type: StaticString) -> (UInt64?, UInt64) {
        var isWanted = false, isFound = false
        var address: UInt64?
        var size: UInt64 = 0
        _ = forEach { record in
            switch record.type {
            // Each file's records begin with its name.
            case LoaderRecord.MODINFO_NAME:
                if address != nil { isFound = true }
                isWanted = false
            case LoaderRecord.MODINFO_TYPE: isWanted = !isFound && isText(type, record)
            case LoaderRecord.MODINFO_ADDR where isWanted && record.size == 8: address = load(UInt64.self, at: record.offset)
            case LoaderRecord.MODINFO_SIZE where isWanted && record.size == 8: size = load(UInt64.self, at: record.offset)
            default: break
            }
        }
        return (address, size)
    }

    /// The random bytes that the loader got from the firmware (`entropy_efi_seed`), folded
    /// into one word. Nil when there are none.
    public func entropy() -> UInt64? {
        // Sound: only compared.
        guard unsafe start != nil else { return nil }
        var isSeed = false
        var address: UInt64?
        var size: UInt64 = 0
        _ = forEach { record in
            switch record.type {
            case LoaderRecord.MODINFO_NAME: isSeed = false
            case LoaderRecord.MODINFO_TYPE: isSeed = isText("boot_entropy_platform", record)
            case LoaderRecord.MODINFO_ADDR where isSeed: address = load(UInt64.self, at: record.offset)
            case LoaderRecord.MODINFO_SIZE where isSeed: size = load(UInt64.self, at: record.offset)
            default: break
            }
        }
        // Sound: the record says that the loader put that many bytes there.
        guard let address, size > 0, size <= UInt64(Self.limit), let seed = unsafe bytes(at: address) else { return nil }
        var folded: UInt64 = 0xcbf2_9ce4_8422_2325
        for offset in 0..<Int(size) {
            // FNV-1a. Sound: inside the seed.
            folded = unsafe (folded ^ UInt64(seed.load(fromByteOffset: offset, as: UInt8.self))) &* 0x100_0000_01b3
        }
        return folded
    }

    /// Whether the record holds `text` and its zero byte.
    private func isText(_ text: StaticString, _ record: Record) -> Bool {
        guard record.size == text.utf8CodeUnitCount + 1 else { return false }
        for index in 0..<text.utf8CodeUnitCount {
            // Sound: a StaticString's pointer is to that many bytes.
            if unsafe load(UInt8.self, at: record.offset + index) != text.utf8Start[index] { return false }
        }
        return true
    }

    public func report() {
        // Sound: only compared.
        guard unsafe start != nil else { return log("  no metadata") }
        var files = 0
        var name: Record?
        var howto: UInt32?
        var kernelEnd: UInt64?
        let isWhole = forEach { record in
            switch record.type {
            case LoaderRecord.MODINFO_NAME:
                files += 1
                if name == nil { name = record }
            case LoaderRecord.MODINFO_METADATA | LoaderRecord.MODINFOMD_HOWTO: howto = load(UInt32.self, at: record.offset)
            case LoaderRecord.MODINFO_METADATA | LoaderRecord.MODINFOMD_KERNEND: kernelEnd = load(UInt64.self, at: record.offset)
            default: break
            }
        }
        guard isWhole else { return log("  the metadata has no end") }
        if let name, name.size > 0 {
            // Sound: as in `load`. The size counts the zero byte at the end.
            let text = unsafe Span<UInt8>(_unsafeStart: (start! + name.offset).assumingMemoryBound(to: UInt8.self), count: name.size - 1)
            log("  loaded \(files) files, the first is \(text)")
        }
        if let howto { log("  boot howto \(hex: howto)") }
        if let kernelEnd { log("  loaded end \(hex: kernelEnd)") }
    }
}

/// A file that the loader put in memory after the kernel.
public struct PreloadedFile: ~Escapable {
    public let bytes: RawSpan
    /// Where its first byte is.
    public let physical: Address<Physical>

    @_lifetime(copy bytes)
    init(_ bytes: RawSpan, _ physical: Address<Physical>) {
        self.bytes = bytes
        self.physical = physical
    }
}
