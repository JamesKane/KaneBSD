// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// The table of ids (docs/lld/process-lifecycle.md, Who owns what). A number is free when it
// is no process's, group's, session's or reaper subtree's: stock's four bitmaps, and its
// `fork_findpid`. The tree's lock guards it. All its memory is made with it, so nothing here
// allocates.

/// What holds a number. The fourth holder, a reaper's subtree, is counted apart, since many
/// processes have one.
public enum IdMark: Int, Sendable {
    case process, group, session
}

public struct ProcessIds<Member: BitwiseCopyable, GroupName: BitwiseCopyable>: ~Copyable {
    /// `PID_MAX`.
    public static var largest: Int32 { 99999 }
    private static var buckets: Int { 4096 }

    /// Numbers are below this: `kern.pid_max`.
    public let limit: Int32
    public private(set) var last: Int32 = 0
    /// `kern.randompid`.
    public private(set) var randomModulus: Int32 = 0
    /// A bit for each number, for each mark.
    private var processes, groups, sessions: Table<UInt64>
    /// How many processes are in the subtree of each number.
    private var subtrees: Table<UInt32>
    /// The first of each chain that finds by number.
    private var processHeads: Table<Member?>
    private var groupHeads: Table<GroupName?>

    /// `limit` is kept between 300 and `largest`, as stock keeps its tunable. `ENOMEM`.
    public init(limit wanted: Int32 = 99999) throws(Errno) {
        let limit = min(max(wanted, 300), Self.largest)
        // Made before they are the fields: Swift cannot end a value that is half made.
        let words = (Int(limit) + 63) / 64
        let processes = try Self.filled(words, UInt64(0))
        let groups = try Self.filled(words, UInt64(0))
        let sessions = try Self.filled(words, UInt64(0))
        let subtrees = try Self.filled(Int(limit), UInt32(0))
        let processHeads: Table<Member?> = try Self.filled(Self.buckets, nil)
        let groupHeads: Table<GroupName?> = try Self.filled(Self.buckets, nil)
        self.limit = limit
        self.processes = processes
        self.groups = groups
        self.sessions = sessions
        self.subtrees = subtrees
        self.processHeads = processHeads
        self.groupHeads = groupHeads
    }

    private static func filled<Element: BitwiseCopyable>(_ count: Int, _ value: Element) throws(Errno) -> Table<Element> {
        var table = try Table<Element>(capacity: count)
        for _ in 0..<count { try table.append(value) }
        return table
    }

    // MARK: Numbers

    /// The next free number, which is now a process's: stock's `fork_findpid`. `random` is
    /// used with `kern.randompid`. `EAGAIN` when there is none.
    public mutating func reserve(random: UInt32 = 0) throws(Errno) -> Int32 {
        var wanted = last &+ 1
        if randomModulus != 0 { wanted &+= Int32(random % UInt32(randomModulus)) }
        while true {
            if wanted >= limit { wanted = 2 }
            if let found = firstFree(from: wanted) {
                last = found
                mark(.process, found)
                return found
            }
            if wanted == 2 { throw .EAGAIN }
            wanted = 2
        }
    }

    private borrowing func firstFree(from start: Int32) -> Int32? {
        var word = Int(start) / 64
        // Those below the start count as taken.
        var below: UInt64 = (1 << UInt64(start & 63)) - 1
        while word < processes.count {
            var taken = processes[word] | groups[word] | sessions[word] | below
            // A subtree's number is rare, so its count is looked at only for a free bit.
            while taken != .max {
                let bit = (~taken).trailingZeroBitCount
                let number = word * 64 + bit
                if number >= Int(limit) { return nil }
                if subtrees[number] == 0 { return Int32(number) }
                taken |= 1 << UInt64(bit)
            }
            below = 0
            word += 1
        }
        return nil
    }

    public mutating func mark(_ what: IdMark, _ number: Int32) {
        precondition(!has(what, number), "a number is taken twice for one use")
        let word = Int(number) / 64, bit: UInt64 = 1 << UInt64(number & 63)
        switch what {
        case .process: processes[word] |= bit
        case .group: groups[word] |= bit
        case .session: sessions[word] |= bit
        }
    }

    public mutating func clear(_ what: IdMark, _ number: Int32) {
        precondition(has(what, number), "a number is given back that was not taken")
        let word = Int(number) / 64, bit: UInt64 = 1 << UInt64(number & 63)
        switch what {
        case .process: processes[word] &= ~bit
        case .group: groups[word] &= ~bit
        case .session: sessions[word] &= ~bit
        }
    }

    public borrowing func has(_ what: IdMark, _ number: Int32) -> Bool {
        let word = Int(number) / 64, bit: UInt64 = 1 << UInt64(number & 63)
        switch what {
        case .process: return processes[word] & bit != 0
        case .group: return groups[word] & bit != 0
        case .session: return sessions[word] & bit != 0
        }
    }

    public mutating func joinSubtree(_ number: Int32) { subtrees[Int(number)] += 1 }
    public mutating func leaveSubtree(_ number: Int32) { subtrees[Int(number)] -= 1 }
    public borrowing func subtreeCount(_ number: Int32) -> UInt32 { subtrees[Int(number)] }

    /// Whether any mark is left.
    public borrowing func isTaken(_ number: Int32) -> Bool {
        has(.process, number) || has(.group, number) || has(.session, number) || subtrees[Int(number)] != 0
    }

    /// Stock's `sysctl_kern_randompid`.
    public mutating func setRandomModulus(_ value: Int32, random: UInt32) {
        if value == 0 {
            randomModulus = 0
        } else if value == 1 {
            randomModulus = 100 + Int32(random % 1024)
        } else if value < 0 || value > limit - 100 {
            randomModulus = limit - 100
        } else {
            randomModulus = max(value, 100)
        }
    }

    // MARK: Chains

    private static func bucket(_ number: Int32) -> Int { Int(UInt32(bitPattern: number)) & (buckets - 1) }

    public borrowing func firstProcess(at number: Int32) -> Member? { processHeads[Self.bucket(number)] }
    public borrowing func firstGroup(at number: Int32) -> GroupName? { groupHeads[Self.bucket(number)] }
    public mutating func setFirstProcess(_ member: Member?, at number: Int32) {
        processHeads[Self.bucket(number)] = member
    }
    public mutating func setFirstGroup(_ group: GroupName?, at number: Int32) {
        groupHeads[Self.bucket(number)] = group
    }
}
