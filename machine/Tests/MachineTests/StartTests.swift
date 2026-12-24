// SPDX-License-Identifier: BSD-2-Clause
import Testing
@testable import KernelFoundation
@testable import Machine

/// Starts every block that can, in the start order, round after round, as the kernel does.
private func startAll(_ machine: borrowing Resolved, fail: BlockId? = nil) {
    var more = true
    while more {
        more = false
        for index in 0..<machine.order.count {
            let block = machine.order.block(index)
            guard machine.states.begin(block, in: machine.graph) == .starting else { continue }
            if block == fail { machine.states.failed(block, .EIO) } else { machine.states.started(block) }
            more = true
        }
    }
}

@Suite struct Starting {
    @Test(arguments: samples.prefix(7)) func theOrderRespectsTheEdges(_ sample: Sample) throws {
        try resolved(try sample.firmware()) { machine in
            var place = [Int](repeating: -1, count: machine.graph.count)
            for index in 0..<machine.order.count { place[machine.order.block(index).place] = index }
            #expect(!place.contains(-1))
            for source in 0..<machine.graph.count {
                let id = BlockId(UInt16(source))
                let edges = machine.graph.edges(of: id)
                for index in 0..<edges.count where machine.graph.mustStartFirst(edges[index], from: id) {
                    let first = place[edges[index].to.place] < place[source]
                    #expect(first, "block \(source), edge \(index)")
                }
            }
        }
    }

    /// With a driver for all, one pass in the order starts everything that is not disabled or wrong.
    @Test(arguments: samples.prefix(7)) func onePassStartsAll(_ sample: Sample) throws {
        try resolved(try sample.firmware()) { machine in
            for index in 0..<machine.order.count {
                let block = machine.order.block(index)
                if machine.states.begin(block, in: machine.graph) == .starting { machine.states.started(block) }
            }
            for place in 0..<machine.graph.count {
                let state = machine.states.state(of: BlockId(UInt16(place)))
                let isDone = state == .started || state == .disabled || state == .wrong
                #expect(isDone, "block \(place): \(String(describing: state))")
            }
        }
    }

    @Test func aFailedBlockStopsThoseThatNeedIt() throws {
        try resolved(Firmware(isa: .riscv64, deviceTree: riscvTree(soc: [uart("serial@1000", at: 0x1000)]))) { machine in
            let plic = machine.id("plic@c000000")
            let serial = machine.id("serial@1000")
            // Not yet: its controller has not started.
            let early = machine.states.begin(serial, in: machine.graph)
            #expect(early == .waiting(on: plic))
            let edges = machine.graph.edges(of: serial)
            startAll(machine, fail: plic)
            let states = (machine.states.state(of: plic), machine.states.state(of: serial))
            #expect(states.0 == .failed(.EIO))
            #expect(states.1 == .waiting(on: plic))
            // A block that has failed is not begun again.
            let again = machine.states.begin(plic, in: machine.graph)
            #expect(again == .failed(.EIO))
            for index in 0..<edges.count {
                let connected = machine.states.isConnected(edges[index], from: serial, in: machine.graph)
                #expect(!connected)
            }
        }
    }

    @Test func aControllerWithNoDriver() throws {
        try resolved(Firmware(isa: .riscv64, deviceTree: riscvTree(soc: [uart("serial@1000", at: 0x1000)]))) { machine in
            let plic = machine.id("plic@c000000")
            let serial = machine.id("serial@1000")
            machine.states.noDriver(plic)
            let host = Host()
            let state = Host.$current.withValue(host) { machine.states.begin(serial, in: machine.graph) }
            #expect(state == .starting)
            let second = machine.states.begin(serial, in: machine.graph)
            #expect(second == .starting)
            let said = host.lines.contains { $0.contains("starts without interrupt 0") }
            #expect(said)
            machine.states.started(serial)
            // `noDriver` is only for what has not begun.
            machine.states.noDriver(serial)
            let kept = machine.states.state(of: serial)
            #expect(kept == .started)
        }
    }

    @Test func startedInterrupts() throws {
        try resolved(Firmware(isa: .riscv64, deviceTree: riscvTree(soc: [uart("serial@1000", at: 0x1000)]))) { machine in
            startAll(machine)
            let serial = machine.id("serial@1000")
            let edges = machine.graph.edges(of: serial)
            var connected: [Bool] = []
            for index in 0..<edges.count {
                connected.append(machine.states.isConnected(edges[index], from: serial, in: machine.graph))
            }
            // The bus, and the interrupt.
            #expect(connected == [false, true])
        }
    }
}

@Suite struct Allocations {
    /// Each allocation in turn fails: ENOMEM, and nothing is left behind.
    @Test(arguments: samples) func noMemory(_ sample: Sample) throws {
        let firmware = try sample.firmware()
        for count in 0..<1000 {
            let host = Host()
            host.allocationsLeft = count
            var isDone = false
            do {
                try Host.$current.withValue(host) { try resolved(firmware) { _ in } }
                isDone = true
            } catch let error as Errno {
                #expect(error == .ENOMEM)
            }
            let live = host.liveAllocations
            #expect(live == 0, "allocation \(count)")
            if isDone || live != 0 {
                #expect(count > 0)
                return
            }
        }
        Issue.record("still no end after 1000 allocations")
    }
}
