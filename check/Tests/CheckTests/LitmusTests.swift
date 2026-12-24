// SPDX-License-Identifier: BSD-2-Clause
// The standard litmus tests: each right with its orderings, and wrong without
// any one of them.
import Check
import Testing

/// Message passing: data, then a flag that says it is there.
private func passing(_ store: StoreOrdering, _ load: LoadOrdering) -> (Model) -> Void {
    { m in
        let data: Atomic<UInt32> = m.atomic("data")
        let flag: Atomic<UInt32> = m.atomic("flag")
        m.thread("writer") {
            data.store(1, ordering: .relaxed)
            flag.store(1, ordering: store)
        }
        m.thread("reader") {
            if flag.load(ordering: load) == 1 { m.expect(data.load(ordering: .relaxed) == 1, "the flag is up, the data is old") }
        }
    }
}

private func fencedPassing(release: Bool, acquire: Bool) -> (Model) -> Void {
    { m in
        let data: Atomic<UInt64> = m.atomic("data")
        let flag: Atomic<UInt8> = m.atomic("flag")
        m.thread("writer") {
            data.store(1, ordering: .relaxed)
            if release { m.fence(.releasing) }
            flag.store(1, ordering: .relaxed)
        }
        m.thread("reader") {
            if flag.load(ordering: .relaxed) == 1 {
                if acquire { m.fence(.acquiring) }
                m.expect(data.load(ordering: .relaxed) == 1, "the flag is up, the data is old")
            }
        }
    }
}

/// Store buffering: each writes its own, then reads the other's.
private func buffering(_ stores: [StoreOrdering], _ loads: [LoadOrdering], fences: [Bool] = [false, false]) -> (Model) -> Void {
    { m in
        let x: Atomic<UInt32> = m.atomic("x"), y: Atomic<UInt32> = m.atomic("y")
        var read: [UInt32] = [1, 1]
        for (t, (own, other)) in [(x, y), (y, x)].enumerated() {
            m.thread {
                own.store(1, ordering: stores[t])
                if fences[t] { m.fence(.sequentiallyConsistent) }
                read[t] = other.load(ordering: loads[t])
            }
        }
        m.atEnd { read == [0, 0] ? "both read 0" : nil }
    }
}

/// Independent reads of independent writes: may two readers disagree on the order?
private func iriw(_ stores: [StoreOrdering], _ loads: [LoadOrdering]) -> (Model) -> Void {
    { m in
        let x: Atomic<UInt32> = m.atomic("x"), y: Atomic<UInt32> = m.atomic("y")
        var read: [UInt32] = [0, 0, 0, 0]
        m.thread { x.store(1, ordering: stores[0]) }
        m.thread { y.store(1, ordering: stores[1]) }
        m.thread {
            read[0] = x.load(ordering: loads[0])
            read[1] = y.load(ordering: loads[1])
        }
        m.thread {
            read[2] = y.load(ordering: loads[2])
            read[3] = x.load(ordering: loads[3])
        }
        m.atEnd { read == [1, 0, 1, 0] ? "the readers saw the writes in opposite orders" : nil }
    }
}

struct LitmusTests {
    @Test func messagePassing() {
        verify("MP release/acquire", passing(.releasing, .acquiring))
        verify("MP no release", .assertion, passing(.relaxed, .acquiring))
        verify("MP no acquire", .assertion, passing(.releasing, .relaxed))
        verify("MP seq_cst", passing(.sequentiallyConsistent, .sequentiallyConsistent))
    }

    @Test func messagePassingWithFences() {
        verify("MP fences", fencedPassing(release: true, acquire: true))
        verify("MP no release fence", .assertion, fencedPassing(release: false, acquire: true))
        verify("MP no acquire fence", .assertion, fencedPassing(release: true, acquire: false))
    }

    @Test func storeBuffering() {
        let sc: StoreOrdering = .sequentiallyConsistent, load: LoadOrdering = .sequentiallyConsistent
        verify("SB seq_cst", buffering([sc, sc], [load, load]))
        for t in 0..<2 {
            var stores = [sc, sc], loads = [load, load]
            stores[t] = .releasing
            verify("SB store \(t) release", .assertion, buffering(stores, [load, load]))
            loads[t] = .acquiring
            verify("SB load \(t) acquire", .assertion, buffering([sc, sc], loads))
        }
        let relaxed: [StoreOrdering] = [.relaxed, .relaxed], loads: [LoadOrdering] = [.relaxed, .relaxed]
        verify("SB fences", buffering(relaxed, loads, fences: [true, true]))
        verify("SB no fence 0", .assertion, buffering(relaxed, loads, fences: [false, true]))
        verify("SB no fence 1", .assertion, buffering(relaxed, loads, fences: [true, false]))
        for t in 0..<2 {
            verify("SB fence \(t) weakened", .assertion, plant: Plant(weakened: [t: [.fences]]),
                   buffering(relaxed, loads, fences: [true, true]))
            verify("SB seq_cst \(t) weakened", .assertion, plant: Plant(weakened: [t: [.sequential]]),
                   buffering([sc, sc], [load, load]))
        }
    }

    /// The first load of each reader needs only acquire. The stores and the
    /// second loads need seq_cst.
    @Test func independentReads() {
        let sc = [StoreOrdering](repeating: .sequentiallyConsistent, count: 2)
        let loads: [LoadOrdering] = [.acquiring, .sequentiallyConsistent, .acquiring, .sequentiallyConsistent]
        verify("IRIW", iriw(sc, loads))
        verify("IRIW all seq_cst", iriw(sc, [LoadOrdering](repeating: .sequentiallyConsistent, count: 4)))
        for i in 0..<2 {
            var weak = sc
            weak[i] = .releasing
            verify("IRIW store \(i) release", .assertion, iriw(weak, loads))
        }
        for i in 0..<4 {
            var weak = loads
            weak[i] = i % 2 == 0 ? .relaxed : .acquiring
            verify("IRIW load \(i) weaker", .assertion, iriw(sc, weak))
        }
    }

    /// Write to read causality: what the first thread did reaches the third through the second.
    @Test func causality() {
        func model(_ middle: (LoadOrdering, StoreOrdering), _ last: LoadOrdering) -> (Model) -> Void {
            { m in
                let x: Atomic<UInt32> = m.atomic("x"), y: Atomic<UInt32> = m.atomic("y")
                m.thread { x.store(1, ordering: .releasing) }
                m.thread { if x.load(ordering: middle.0) == 1 { y.store(1, ordering: middle.1) } }
                m.thread { if y.load(ordering: last) == 1 { m.expect(x.load(ordering: .relaxed) == 1, "y came without x") } }
            }
        }
        verify("WRC", model((.acquiring, .releasing), .acquiring))
        // Enough: having read x itself, the second thread passes that on. Nobody after it reads an older x.
        verify("WRC middle load relaxed", model((.relaxed, .releasing), .acquiring))
        verify("WRC middle store relaxed", .assertion, model((.acquiring, .relaxed), .acquiring))
        verify("WRC last load relaxed", .assertion, model((.acquiring, .releasing), .relaxed))
    }

    /// Read to write causality: a reader and a writer agree on when x was written. The
    /// reader's first load needs only acquire, and this is where seq_cst loads are weakest.
    @Test func readToWriteCausality() {
        func model(_ first: LoadOrdering, _ second: LoadOrdering, _ store: StoreOrdering, _ last: LoadOrdering) -> (Model) -> Void {
            { m in
                let x: Atomic<UInt32> = m.atomic("x"), y: Atomic<UInt32> = m.atomic("y")
                var read: [UInt32] = [0, 1, 1]
                m.thread { x.store(1, ordering: .sequentiallyConsistent) }
                m.thread {
                    read[0] = x.load(ordering: first)
                    read[1] = y.load(ordering: second)
                }
                m.thread {
                    y.store(1, ordering: store)
                    read[2] = x.load(ordering: last)
                }
                m.atEnd { read == [1, 0, 0] ? "x was written before y for one, and after it for the other" : nil }
            }
        }
        let load: LoadOrdering = .sequentiallyConsistent, store: StoreOrdering = .sequentiallyConsistent
        verify("RWC", model(.acquiring, load, store, load))
        verify("RWC first load relaxed", .assertion, model(.relaxed, load, store, load))
        verify("RWC second load acquire", .assertion, model(.acquiring, .acquiring, store, load))
        verify("RWC store release", .assertion, model(.acquiring, load, .releasing, load))
        verify("RWC last load acquire", .assertion, model(.acquiring, load, store, .acquiring))
    }

    /// One location has one order, for everyone, even when everything is relaxed.
    @Test func coherence() {
        verify("CoRR") { m in
            let x: Atomic<UInt32> = m.atomic("x")
            var seen: [[UInt32]] = [[0, 0], [0, 0]]
            m.thread { x.store(1, ordering: .relaxed) }
            m.thread { x.store(2, ordering: .relaxed) }
            for r in 0..<2 {
                m.thread {
                    seen[r][0] = x.load(ordering: .relaxed)
                    seen[r][1] = x.load(ordering: .relaxed)
                }
            }
            m.atEnd {
                for r in seen where r[0] != 0 && r[1] == 0 { return "a read went back to the start" }
                let a = seen[0], b = seen[1]
                return a == [1, 2] && b == [2, 1] || a == [2, 1] && b == [1, 2] ? "two orders of one location" : nil
            }
        }
        verify("CoWW, CoWR") { m in
            let x: Atomic<UInt32> = m.atomic("x")
            m.thread {
                x.store(1, ordering: .relaxed)
                x.store(2, ordering: .relaxed)
                m.expect(x.load(ordering: .relaxed) != 1, "read behind its own store")
            }
            m.atEnd { x.value == 2 ? nil : "its own stores changed places" }
        }
        verify("CoRW") { m in
            let x: Atomic<UInt32> = m.atomic("x")
            var read: UInt32 = 0
            m.thread { x.store(1, ordering: .relaxed) }
            m.thread {
                read = x.load(ordering: .relaxed)
                x.store(2, ordering: .relaxed)
            }
            m.atEnd { read == 1 && x.value == 1 ? "a store went before what it had read" : nil }
        }
    }

    /// 2+2W: a later store may come first in another location's order.
    @Test func storesReorder() {
        func model(_ second: StoreOrdering) -> (Model) -> Void {
            { m in
                let x: Atomic<UInt32> = m.atomic("x"), y: Atomic<UInt32> = m.atomic("y")
                for (first, then) in [(x, y), (y, x)] {
                    m.thread {
                        first.store(1, ordering: second)
                        then.store(2, ordering: second)
                    }
                }
                m.atEnd { x.value == 1 && y.value == 1 ? "both first stores are last" : nil }
            }
        }
        verify("2+2W seq_cst", model(.sequentiallyConsistent))
        verify("2+2W relaxed", .assertion, model(.relaxed))
        func fenced(_ fences: Bool) -> (Model) -> Void {
            { m in
                let x: Atomic<UInt32> = m.atomic("x"), y: Atomic<UInt32> = m.atomic("y")
                for (first, then) in [(x, y), (y, x)] {
                    m.thread {
                        first.store(1, ordering: .relaxed)
                        if fences { m.fence(.sequentiallyConsistent) }
                        then.store(2, ordering: .relaxed)
                    }
                }
                m.atEnd { x.value == 1 && y.value == 1 ? "both first stores are last" : nil }
            }
        }
        verify("2+2W fences", fenced(true))
        verify("2+2W no fences", .assertion, fenced(false))
    }

    /// Store buffering where the store is an exchange: its release does not
    /// order it before the load.
    @Test func storeBufferingWithUpdates() {
        func model(_ store: UpdateOrdering) -> (Model) -> Void {
            { m in
                let x: Atomic<UInt32> = m.atomic("x"), y: Atomic<UInt32> = m.atomic("y")
                var read: [UInt32] = [1, 1]
                for (t, (own, other)) in [(x, y), (y, x)].enumerated() {
                    m.thread {
                        own.exchange(1, ordering: store)
                        read[t] = other.load(ordering: .sequentiallyConsistent)
                    }
                }
                m.atEnd { read == [0, 0] ? "both read 0" : nil }
            }
        }
        verify("SB seq_cst exchange", model(.sequentiallyConsistent))
        verify("SB acq_rel exchange", .assertion, model(.acquiringAndReleasing))
    }

    /// Load buffering, which ARM64 allows and this model does not show. The test
    /// records the limit (Memory.swift).
    @Test func loadBufferingIsNotShown() {
        verify("LB relaxed") { m in
            let x: Atomic<UInt32> = m.atomic("x"), y: Atomic<UInt32> = m.atomic("y")
            var read: [UInt32] = [0, 0]
            for (t, (from, to)) in [(x, y), (y, x)].enumerated() {
                m.thread {
                    read[t] = from.load(ordering: .relaxed)
                    to.store(1, ordering: .relaxed)
                }
            }
            m.atEnd { read == [1, 1] ? "both read a later store" : nil }
        }
    }

    /// An update carries on the release of what it read, however relaxed it is.
    @Test func releaseSequence() {
        func model(_ first: StoreOrdering) -> (Model) -> Void {
            { m in
                let data: Plain<UInt32> = m.plain("data")
                let count: Atomic<UInt32> = m.atomic("count")
                m.thread {
                    data.store(1)
                    count.store(1, ordering: first)
                }
                m.thread {
                    count.wait(ordering: .relaxed) { $0 == 1 }
                    count.wrappingAdd(1, ordering: .relaxed)
                }
                m.thread {
                    count.wait(ordering: .acquiring) { $0 == 2 }
                    m.expect(data.load() == 1, "old data")
                }
            }
        }
        verify("release sequence", model(.releasing))
        verify("release sequence, no release", .race, model(.relaxed))
    }
}
