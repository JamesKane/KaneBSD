// SPDX-License-Identifier: BSD-2-Clause
// TEMPORARY: frames of one page from a small pool, until the buddy lists are here.
import Arch
import CFoundation
import Core
import KernelFoundation

/// The free pages, each with the next one's address in its first word.
private let pool = Late<SpinLock<UInt64>>()

private func link(_ page: UInt64) -> UnsafeMutablePointer<UInt64> {
    // Sound: a free page of the pool, seen through the direct map.
    unsafe UnsafeMutablePointer<UInt64>(bitPattern: UInt(directMapped(Address(page)).rawValue))!
}

private func give(_ page: UInt64) {
    withInterruptsMasked { masked in
        pool.value.withLock(&masked) { head, _ in
            // Sound: the page is free now.
            unsafe link(page).pointee = head
            head = page
        }
    }
}

private func take(_ zeroed: Bool) -> UInt64 {
    let page = withInterruptsMasked { masked in
        pool.value.withLock(&masked) { head, _ in
            let page = head
            // Sound: a free page holds the next.
            if page != 0 { head = unsafe link(page).pointee }
            return page
        }
    }
    if page != 0 && zeroed {
        // Sound: the page is the caller's now.
        unsafe link(page).initialize(repeating: 0, count: 512)
    }
    return page
}

func startTemporaryFrames(_ runs: inout MemoryRuns, _ spare: borrowing SpareTablePages) {
    let pages: UInt64 = 1024
    guard let memory = runs.take(pages: pages) else { panic("no memory for the temporary frames") }
    do throws(Errno) {
        try pool.start(SpinLock(0, rank: .frames))
        try temporaryFrames.start(TemporaryFrameSource(take: { take($0) }, give: { give($0) }))
    } catch {
        panic("temporary frames")
    }
    for page in 0..<pages { give(memory.rawValue + page * 4096) }
    for page in 0..<spare.count { give(spare.first.rawValue + UInt64(page) * 4096) }
}
