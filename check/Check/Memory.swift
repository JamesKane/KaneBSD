// SPDX-License-Identifier: BSD-2-Clause
//
// The memory model.
//
// A view machine: the promising semantics of Kang et al. without its promises.
// Each atomic location keeps every value written to it, in coherence order. Each
// thread has a view: for each location, the oldest value it may still read. A
// load picks any value at or after that. A store goes anywhere after it, not
// only at the end. A release hands its view to whoever acquires what it wrote,
// and so does a release fence, through later relaxed stores, to an acquire fence
// after relaxed loads. An atomic update reads one value and writes the next to
// it, so nothing comes between them, and it passes on the view it read (a
// release sequence).
//
// Sequential consistency. A seq_cst fence exchanges its thread's view with one
// global view. A seq_cst store puts its location into that view. A seq_cst load
// reads no older than that view was at its thread's last acquiring or seq_cst
// operation: the load may run ahead of what came after that, as LDAR runs ahead
// of an earlier LDR or STR. Neither access orders the thread's other accesses.
//
// ALLOWED, between accesses of one thread to different locations, unless an
// ordering or fence forbids it:
//   - a store after a later load (store buffering);
//   - a load after a later load (a missing acquire);
//   - a store after a later store (a missing release), and so a later store
//     coming earlier in another location's coherence order;
//   - two threads seeing two other threads' stores in different orders (IRIW),
//     even with acquire loads. ARM64 and RISC-V never do that, and C11 does.
// The model is C11's here and in the next two, so it can fail code that those
// machines happen to run correctly: a release store may pass a later acquire
// load, and two release stores by each of two threads order nothing (2+2W).
// Address, data and control dependencies order nothing, as in Swift.
//
// NOT SHOWN, though ARM64 and RISC-V allow it:
//   - a load after a later store (load buffering). Nothing is read that has not
//     been written yet. A missing release or acquire whose only effect is this
//     is still found when the data is plain, because the race detector sees
//     that nothing orders the accesses. It is not found when the data is atomic;
//   - anything that needs accesses of mixed size to the same bytes;
//   - the compiler's own reordering, around an interrupt as elsewhere. An
//     interrupt is taken between two operations in the order written. There is
//     no compiler-only fence: a thread and its handler hand over plain data
//     with release and acquire, or by turning interrupts off;
//   - DMB LD, DMB ST and FENCE's read and write sets as such: only the orderings
//     of C11 can be written. TLB and cache maintenance, device memory, DSB, ISB
//     and instruction fetch are not memory here at all.
//
// Plain accesses have no weak behaviour of their own: two of them unordered,
// one a write, is a failure (happens-before, by vector clocks).

/// What a thread knows, and what a message passes on.
struct View: Hashable {
    /// For each atomic location, the position of the oldest value still readable.
    var seen: [UInt32]
    /// For each thread and handler, how much of it happened before. For races.
    var clock: [UInt32]

    mutating func join(_ other: View) {
        seen.join(other.seen)
        clock.join(other.clock)
    }
}

extension [UInt32] {
    /// Each element the greater of the two.
    mutating func join(_ other: [UInt32]) {
        for i in indices { self[i] = Swift.max(self[i], other[i]) }
    }
}

/// One value of an atomic location.
struct Message: Hashable {
    var value: UInt64
    var view: View
    /// Written by an update that read the one before: nothing goes between.
    var glued = false
}

/// A thread's or handler's views.
struct Observer: Hashable {
    /// What it knows now.
    var current: View
    /// What its relaxed loads read past: an acquire fence takes it.
    var acquirable: View
    /// What it knew at its last release fence: its relaxed stores pass it on.
    var released: View
    /// The global seq_cst view when it last did something that a later load
    /// cannot run ahead of: the oldest its seq_cst loads may read.
    var ordered: [UInt32]

    init(_ empty: View) { (current, acquirable, released, ordered) = (empty, empty, empty, empty.seen) }
}

/// An ordering, taken apart.
struct Strength {
    var acquire = false
    var release = false
    var sequential = false

    var name: String {
        if sequential { return "seq_cst" }
        return acquire ? (release ? "acq_rel" : "acquire") : (release ? "release" : "relaxed")
    }
}
