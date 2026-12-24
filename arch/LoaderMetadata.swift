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

    /// Whether the loader's environment, which `loader.conf` fills, has `name` set to `value`.
    public func isSet(_ name: StaticString, to value: StaticString) -> Bool {
        // Sound: only compared.
        guard unsafe start != nil else { return false }
        var found: UInt64?
        _ = forEach { record in
            if record.type == LoaderRecord.MODINFO_METADATA | LoaderRecord.MODINFOMD_ENVP {
                found = load(UInt64.self, at: record.offset)
            }
        }
        // Sound: the environment is `name=value` strings, each with a zero byte at its end,
        // and one more zero byte after the last.
        guard let found, let environment = unsafe bytes(at: found) else { return false }
        var offset = 0

        /// Passes the bytes of `text`, when they are next.
        func take(_ text: StaticString) -> Bool {
            for index in 0..<text.utf8CodeUnitCount {
                // Sound: a zero byte ends the match, so nothing past a string's end is read.
                guard unsafe environment.load(fromByteOffset: offset, as: UInt8.self) == text.utf8Start[index] else { return false }
                offset += 1
            }
            return true
        }
        /// The next byte, which is then passed.
        func next() -> UInt8 {
            defer { offset += 1 }
            // Sound: the caller stops at the zero byte of a string, or of the environment.
            return unsafe environment.load(fromByteOffset: offset, as: UInt8.self)
        }

        while offset < Self.limit {
            let first = offset
            if take(name), next() == 0x3d, take(value), next() == 0 { return true }
            offset = first
            if next() == 0 { return false }
            while next() != 0 {}
        }
        return false
    }

    /// The number that the loader's environment has `name` set to, after `prefix`. Nil when
    /// it is not set to that.
    public func number(of name: StaticString, after prefix: StaticString = "") -> UInt64? {
        // Sound: only compared.
        guard unsafe start != nil else { return nil }
        var found: UInt64?
        _ = forEach { record in
            if record.type == LoaderRecord.MODINFO_METADATA | LoaderRecord.MODINFOMD_ENVP {
                found = load(UInt64.self, at: record.offset)
            }
        }
        // Sound: as in `isSet`.
        guard let found, let environment = unsafe bytes(at: found) else { return nil }
        var offset = 0

        /// The next byte, which is then passed.
        func next() -> UInt8 {
            defer { offset += 1 }
            // Sound: the caller stops at the zero byte of a string, or of the environment.
            return unsafe environment.load(fromByteOffset: offset, as: UInt8.self)
        }
        /// Passes the bytes of `text`, when they are next.
        func take(_ text: StaticString) -> Bool {
            for index in 0..<text.utf8CodeUnitCount {
                // Sound: a zero byte ends the match, so nothing past a string's end is read.
                guard unsafe environment.load(fromByteOffset: offset, as: UInt8.self) == text.utf8Start[index] else { return false }
                offset += 1
            }
            return true
        }

        while offset < Self.limit {
            let first = offset
            if take(name), next() == 0x3d, take(prefix) {
                var number: UInt64 = 0
                var digits = 0
                var byte = next()
                while byte >= 0x30, byte <= 0x39, digits < 19 {
                    number = number * 10 + UInt64(byte - 0x30)
                    digits += 1
                    byte = next()
                }
                if byte == 0, digits > 0 { return number }
            }
            offset = first
            if next() == 0 { return nil }
            while next() != 0 {}
        }
        return nil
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
        var end: UInt64?
        _ = forEach { record in
            if record.type == LoaderRecord.MODINFO_METADATA | LoaderRecord.MODINFOMD_KERNEND, record.size == 8 {
                end = load(UInt64.self, at: record.offset)
            }
        }
        return end
    }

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
