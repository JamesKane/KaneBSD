// SPDX-License-Identifier: BSD-2-Clause
// TEMPORARY: a rough reader of the loader's EFI map, until BootMemory is here.
import Arch
import Core
import KernelFoundation

#if arch(x86_64)
private var mapRecord: UInt32 { 0x9004 }
#elseif arch(arm64)
private var mapRecord: UInt32 { 0x9001 }
#elseif arch(riscv64)
private var mapRecord: UInt32 { 0x9002 }
#endif

private func word(_ address: UInt64) -> UInt64 {
    // Sound: the list and the map in it, which the boot table maps.
    unsafe UnsafeRawPointer(bitPattern: UInt(address))!.loadUnaligned(as: UInt64.self)
}

/// Fills `runs` from the firmware's map. Returns two free pages below 1 MiB, on amd64.
func readTemporaryRuns(_ handoff: Handoff, into runs: inout MemoryRuns) -> Address<Physical>? {
    var record = handoff.metadata
    while UInt32(truncatingIfNeeded: word(record)) != mapRecord {
        precondition(word(record) != 0, "no EFI map")
        record += 8 + ((word(record) >> 32) + 7) & ~7
    }
    let total = word(record + 8), stride = word(record + 16)
    let first = record + 8 + 32
    var startPages: Address<Physical>?
    var cursor: UInt64 = 0
    while true {
        // The lowest RAM above the cursor.
        var found: (start: UInt64, end: UInt64, type: UInt64)?
        var descriptor = first
        while descriptor < first + total {
            let type = word(descriptor) & 0xffff_ffff
            let start = max(word(descriptor + 8), cursor), end = word(descriptor + 8) + 4096 * word(descriptor + 24)
            // Loader's, boot services', runtime's, conventional, ACPI's and PAL's.
            let isRAM = (type >= 1 && type <= 7) || type == 9 || type == 10 || type == 13
            if isRAM, start < end, found == nil || start < found!.start { found = (start, end, type) }
            descriptor += stride
        }
        guard let found else { break }
        cursor = found.end
        // Only conventional memory is free.
        let isUsable = found.type == 7
        var start = found.start
        #if arch(x86_64)
        if start < 0x10_0000 {
            if isUsable, startPages == nil, max(start, 0x1000) + 0x2000 <= min(found.end, 0xa_0000) {
                startPages = Address(max(start, 0x1000))
            }
            let end = min(found.end, 0x10_0000)
            precondition(runs.append(MemoryRun(start: Address(start), pages: (end - start) / 4096, isUsable: false)))
            start = end
        }
        #endif
        precondition(runs.append(MemoryRun(start: Address(start), pages: (found.end - start) / 4096, isUsable: isUsable)))
    }
    return startPages
}
