// SPDX-License-Identifier: BSD-2-Clause
/// The list that FreeBSD's loader leaves in memory: one group of records for each file it
/// loaded, the kernel first. sys/linker.h and each port's metadata.h define it.
@safe public struct LoaderMetadata {
    private let start: UnsafeRawPointer?
    /// A list longer than this is damaged. The loader's own is a few kilobytes.
    private static var limit: Int { 1 << 20 }

    /// The loader's memory must not have been reused.
    @unsafe public init(of handoff: Handoff) {
        // The address is where the kernel was linked to run. Where the loader does not map
        // the kernel there, the list is as far from it as the running code is.
        let address = handoff.metadata &+ handoff.runningAt &- handoff.linkedAt
        unsafe start = UnsafeRawPointer(bitPattern: UInt(address))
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

    public func report(to console: inout EarlyConsole) {
        guard unsafe start != nil else { return console.write("  no metadata\n") }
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
        guard isWhole else { return console.write("  the metadata has no end\n") }
        if let name, name.size > 0 {
            console.write("  file       ")
            // Sound: as in `load`. The size counts the zero byte at the end.
            let text = unsafe Span<UInt8>(_unsafeStart: (start! + name.offset).assumingMemoryBound(to: UInt8.self), count: name.size - 1)
            console.write(bytes: text)
            console.write("\n")
        }
        line("files     ", UInt64(files), &console)
        if let howto { line("boot howto", UInt64(howto), &console) }
        if let kernelEnd { line("loaded end", kernelEnd, &console) }
    }

    private func line(_ name: StaticString, _ value: UInt64, _ console: inout EarlyConsole) {
        console.write("  ")
        console.write(name)
        console.write(" ")
        console.write(hex: value)
        console.write("\n")
    }
}
