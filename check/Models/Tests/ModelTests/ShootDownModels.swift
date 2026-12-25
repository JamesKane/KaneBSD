// SPDX-License-Identifier: BSD-2-Clause
// The model "Shoot-down" of docs/lld/kernel-memory.md, Tests: the kernel's `ShootDown`, with
// the TLBs of CheckedMemory.swift.
import Arch
import Check
import CheckedWorld
import Core
import KernelFoundation
import Testing

/// The kernel's shoot-down, the pages it is used on, and the CPUs' TLBs.
private final class Machine {
    let model: Model
    let world: CheckedWorld
    let tlbs: Tlbs
    let down: ShootDown<CheckedWorld>
    private let states: UnsafeMutablePointer<ShootDownCpu<CheckedWorld>>
    private let cpus: Int

    init(_ model: Model, _ remote: RemoteInvalidation, cpus: Int, pages: Int, starting: Set<Int> = []) {
        self.model = model
        self.cpus = cpus
        world = CheckedWorld(model)
        world.remoteInvalidation = remote
        tlbs = Tlbs.make(world, pages: pages, cpus: cpus, starting: starting)
        // The CPUs that run have joined long ago.
        world.presets["cpus on#0"] = tlbs.cpusOn
        states = .allocate(capacity: cpus)
        down = ShootDown(world, states: states, count: cpus, second: 1, clock: { 0 })
        model.atDrop { [states] in
            states.deinitialize(count: cpus)
            states.deallocate()
        }
    }

    func handler(onCPU cpu: Int, times: Int = 0) {
        model.interrupt(onCPU: cpu, times: times) { [unowned self] in
            var context = InInterrupt()
            down.answer(&context)
        }
    }

    /// What `Mapping.end` does: clear the entry, shoot down, then give the memory back.
    func end(_ page: Int, pages: Int = 1) {
        var context = Sleepable()
        tlbs.unmap(page)
        down.shootDown(Tlbs.range(page, pages: pages), &context)
        tlbs.reuse(page)
    }
}

/// Two CPUs end a mapping each at once, and a third only answers.
private func twoInitiators(_ remote: RemoteInvalidation) -> (Model) -> Void {
    { model in
        let machine = Machine(model, remote, cpus: 3, pages: 2)
        model.thread("first") { machine.end(0) }
        model.thread("second") { machine.end(1) }
        model.thread("third") {}
        for cpu in 0..<3 { machine.handler(onCPU: cpu) }
    }
}

/// Two threads of CPU 0 end a mapping each, and its timer may preempt either of them, twice
/// in all. CPU 1 only answers.
private func twoThreads(_ remote: RemoteInvalidation) -> (Model) -> Void {
    { model in
        let machine = Machine(model, remote, cpus: 2, pages: 2)
        let done = [model.ghost(), model.ghost()]
        func body(_ me: Int) {
            machine.end(me)
            model.disableInterrupts()
            done[me].store(1)
            // Away for good, to the one that still has work.
            if done[1 - me].load() == 0 { model.exit(to: 1 - me) }
            model.enableInterrupts()
        }
        _ = model.stoppedThread("a") { body(0) }
        _ = model.stoppedThread("b") {
            // It is started from a hook or an end, both masked.
            model.enableInterrupts()
            body(1)
        }
        model.makeCPU(first: 0)
        model.thread("other") {}
        machine.handler(onCPU: 0, times: 2)
        machine.handler(onCPU: 1)
        model.afterInterrupt {
            let current = model.currentThread()
            if current < 2, !machine.world.isPinned(current), done[1 - current].load() == 0 {
                model.switchTo(1 - current)
            }
        }
    }
}

/// CPU 0 ends a mapping while CPU 1 starts.
private func oneStarting(_ remote: RemoteInvalidation) -> (Model) -> Void {
    { model in
        let machine = Machine(model, remote, cpus: 2, pages: 1, starting: [1])
        model.thread("initiator") { machine.end(0) }
        model.thread("starting") {
            model.disableInterrupts()
            var context = Pinned()
            machine.down.join(&context)
            machine.tlbs.comesUp(1)
            model.enableInterrupts()
        }
        machine.handler(onCPU: 0)
        machine.handler(onCPU: 1)
    }
}

/// A range of more than 32 pages, for which a CPU drops everything.
private func largeRange(_ remote: RemoteInvalidation) -> (Model) -> Void {
    { model in
        let machine = Machine(model, remote, cpus: 2, pages: 1)
        model.thread("initiator") { machine.end(0, pages: 33) }
        model.thread("other") {}
        machine.handler(onCPU: 0)
        machine.handler(onCPU: 1)
    }
}

@Suite struct ShootDownModels {
    @Test(arguments: [RemoteInvalidation.interrupts, .direct])
    func holds(_ remote: RemoteInvalidation) {
        verify("two initiators, \(remote)", nil, twoInitiators(remote))
        verify("two threads, \(remote)", nil, twoThreads(remote))
        verify("one starting, \(remote)", nil, oneStarting(remote))
        verify("large range, \(remote)", nil, largeRange(remote))
    }

    @Test func plantedBugsOfTheProtocolAreFound() {
        verify("two initiators", .assertion, plant: "reused before the wait", twoInitiators(.interrupts))
        verify("two initiators", .assertion, plant: "answered before invalidating", twoInitiators(.interrupts))
        verify("two initiators", .race, plant: "the bit set before the request", twoInitiators(.interrupts))
        verify("two initiators", .deadlock, plant: "the interrupt before the bit", twoInitiators(.interrupts))
        verify("two threads", .race, plant: "not pinned", twoThreads(.interrupts))
        verify("one starting", .assertion, plant: "no first fence", oneStarting(.interrupts))
        verify("one starting", .assertion, plant: "the flush before the bit", oneStarting(.interrupts))
        verify("one starting", .deadlock, plant: "no handler at the start", oneStarting(.interrupts))
        verify("two initiators", .deadlock, plant: "waits masked", twoInitiators(.interrupts))
    }

    /// Where the hardware invalidates on the others, there is no request and no wait.
    @Test func plantedBugsAreFoundWithDirectInvalidation() {
        verify("two initiators", .assertion, plant: "no first fence", twoInitiators(.direct))
        verify("one starting", .assertion, plant: "no first fence", oneStarting(.direct))
        verify("one starting", .assertion, plant: "the flush before the bit", oneStarting(.direct))
    }
}
