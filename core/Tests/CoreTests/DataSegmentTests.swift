// SPDX-License-Identifier: BSD-2-Clause
import Arch
@testable import Core
import KernelFoundation
import Maps
import Testing

// What the memory calls ask of an address space beyond mapping: the data segment that `break`
// moves, what is there, and the limits that change.

private let layout = MapLayout(first: 1, end: 1 << 20, text: 8, heapEnd: 1 << 12)

@Suite struct DataSegmentTests {
    private func failure(_ body: () throws(Errno) -> Void) -> Errno? {
        do throws(Errno) {
            try body()
            return nil
        } catch {
            return error
        }
    }

    @Test func theBreakMoves() throws {
        let world = HostWorld.withThread()
        var context = Sleepable()
        let space = HostSpace(world, ProgramMap(world, layout))
        // Without a data segment there is nothing to move.
        #expect(failure { () throws(Errno) in
            _ = try space.moveBreak(to: 100 << 12, dataLimit: .max, &context)
        } == .ENOMEM)
        space.setDataSegment(start: 100, pages: 0, &context)
        let limit: UInt64 = 8 << 12
        // Rounded up to a page.
        let grown = try space.moveBreak(to: 102 << 12 | 1, dataLimit: limit, &context)
        #expect(grown == 103 << 12)
        #expect(space.mappedBytes(&context) == 3 << 12)
        #expect(space.isAllMapped(PageSpan(first: 100, count: 3), &context))
        #expect(!space.isAllMapped(PageSpan(first: 100, count: 4), &context))
        #expect(space.residency(of: 100, &context) == false)
        try space.fault(100, .write, holding: false, grows: true, &context)
        #expect(space.residency(of: 100, &context) == true)
        #expect(space.residency(of: 101, &context) == false)
        #expect(space.residency(of: 103, &context) == nil)
        // Below the start: nothing changes, and the end is said.
        let below = try space.moveBreak(to: 0, dataLimit: limit, &context)
        #expect(below == 103 << 12)
        // Past the limit: nothing changes.
        #expect(failure { () throws(Errno) in
            _ = try space.moveBreak(to: 109 << 12, dataLimit: limit, &context)
        } == .ENOMEM)
        let same = try space.moveBreak(to: 103 << 12, dataLimit: limit, &context)
        #expect(same == 103 << 12)
        let shrunk = try space.moveBreak(to: 101 << 12, dataLimit: limit, &context)
        #expect(shrunk == 101 << 12)
        #expect(space.residency(of: 101, &context) == nil)
        #expect(space.mappedBytes(&context) == 1 << 12)
        // Where something else is, it does not grow.
        var request = MapRequest<HostWorld>(.exclusive(102), pages: 1, .read)
        request.alignment = 1
        _ = try space.map(request, &context)
        #expect(failure { () throws(Errno) in
            _ = try space.moveBreak(to: 104 << 12, dataLimit: limit, &context)
        } == .ENOMEM)
        space.endAll(&context)
        world.finishDropped()
        #expect(world.objects.live == 0 && world.spaces.records.isEmpty && world.objects.frames.isEmpty)
    }

    @Test func newLimitsAreTaken() throws {
        let world = HostWorld.withThread()
        var context = Sleepable()
        let space = HostSpace(world, ProgramMap(world, layout))
        space.setLimits(stack: .max, addressSpace: 2, &context)
        #expect(failure { () throws(Errno) in
            _ = try space.map(MapRequest<HostWorld>(.fixed(100), pages: 3, .read), &context)
        } == .ENOMEM)
        space.setLimits(stack: .max, addressSpace: 3, &context)
        _ = try space.map(MapRequest<HostWorld>(.fixed(100), pages: 3, .read), &context)
        space.endAll(&context)
        world.finishDropped()
    }
}
