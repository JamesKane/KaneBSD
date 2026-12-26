// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation

// Step 2 of `execve`: the path, the arguments and the environment, in the kernel's memory
// while the old program's goes (docs/lld/process-lifecycle.md, Execve).

/// Bytes of the kernel's in pieces of a page, so that as many as `ARG_MAX` need no large run
/// of memory.
public struct ByteBlock: ~Copyable {
    private static var piece: Int { 4096 }
    private var pieces: Table<Table<UInt8>>
    public private(set) var count = 0
    /// More than this is `E2BIG`.
    public let limit: Int

    public init(limit: Int) throws(Errno) {
        self.limit = limit
        pieces = try Table(capacity: (limit + Self.piece - 1) / Self.piece)
    }

    /// Makes the piece that the byte at `count` goes into.
    private mutating func grow() throws(Errno) {
        if count < pieces.count * Self.piece { return }
        try pieces.append(try zeroBytes(Self.piece))
    }

    public subscript(index: Int) -> UInt8 {
        pieces[index / Self.piece][index % Self.piece]
    }

    /// `E2BIG`, `ENOMEM`.
    public mutating func append(_ byte: UInt8) throws(Errno) {
        if count >= limit { throw .E2BIG }
        try grow()
        var bytes = pieces[count / Self.piece].mutableContiguousBytes
        bytes.storeBytes(of: byte, toByteOffset: count % Self.piece, as: UInt8.self)
        count += 1
    }

    public mutating func append(_ bytes: RawSpan) throws(Errno) {
        for index in 0..<bytes.byteCount { try append(bytes.load(fromByteOffset: index, as: UInt8.self)) }
    }

    /// The string of the program's at `from`, with its zero. `E2BIG` when it does not fit,
    /// `EFAULT`, `ENOMEM`.
    public mutating func appendString(
        from: UInt, of space: borrowing Use<AddressSpace>, _ context: inout Sleepable
    ) throws(Errno) {
        var at = from
        while true {
            if count >= limit { throw .E2BIG }
            try grow()
            let offset = count % Self.piece
            let room = min(Self.piece - offset, limit - count)
            var bytes = pieces[count / Self.piece].mutableContiguousBytes
            var part = bytes._mutatingExtracting(offset..<offset + room)
            do throws(Errno) {
                let length = try space.object.copyInString(UserInput(truncatingIfNeeded: at), into: &part, &context)
                count += length + 1
                return
            } catch {
                // All of the room was filled, and the string goes on.
                if error != .ENAMETOOLONG { throw error }
                count += room
                at &+= UInt(room)
            }
        }
    }

    /// Copies from `offset` on into `bytes`, as much as is there and fits. Returns how much.
    public borrowing func copy(from offset: Int, into bytes: inout MutableRawSpan) -> Int {
        let wanted = max(min(bytes.byteCount, count - offset), 0)
        for index in 0..<wanted {
            bytes.storeBytes(of: self[offset + index], toByteOffset: index, as: UInt8.self)
        }
        return wanted
    }
}

/// So many zeros.
func zeroBytes(_ count: Int) throws(Errno) -> Table<UInt8> {
    var bytes = try Table<UInt8>(capacity: count)
    for _ in 0..<count { try bytes.append(0) }
    return bytes
}

/// What a new program is given: what `#!` puts first, the arguments and the environment,
/// each string with its zero.
public struct ProgramArguments: ~Copyable {
    /// The interpreter, its argument and the script, which stand where the first argument did.
    var prefix: ByteBlock
    /// The arguments and then the environment, as they came.
    var strings: ByteBlock
    /// How many bytes of `strings` the prefix stands for.
    var skip = 0
    public private(set) var argumentCount = 0
    public private(set) var environmentCount = 0
    /// The arguments' bytes in all.
    public private(set) var argumentBytes = 0
    /// `ARG_MAX`.
    let limit: Int

    public init(limit: Int) throws(Errno) {
        // Locals first: Swift cannot end a value that is half made.
        let prefix = try ByteBlock(limit: limit)
        let strings = try ByteBlock(limit: limit)
        self.limit = limit
        self.prefix = prefix
        self.strings = strings
    }

    /// The bytes of all the strings.
    public var count: Int { prefix.count + strings.count - skip }

    public borrowing func byte(at index: Int) -> UInt8 {
        index < prefix.count ? prefix[index] : strings[index - prefix.count + skip]
    }

    /// From `offset` on into `bytes`. Returns how many.
    public borrowing func copy(from offset: Int, into bytes: inout MutableRawSpan) -> Int {
        let wanted = max(min(bytes.byteCount, count - offset), 0)
        for index in 0..<wanted {
            bytes.storeBytes(of: byte(at: offset + index), toByteOffset: index, as: UInt8.self)
        }
        return wanted
    }

    /// One more argument, for those that the kernel makes a program's arguments from.
    public mutating func addArgument(_ text: RawSpan) throws(Errno) {
        precondition(environmentCount == 0, "an argument after the environment")
        try strings.append(text)
        try strings.append(0)
        argumentCount += 1
        argumentBytes += text.byteCount + 1
    }

    public mutating func addEnvironment(_ text: RawSpan) throws(Errno) {
        try strings.append(text)
        try strings.append(0)
        environmentCount += 1
    }

    /// Both vectors of the running program. `EFAULT` for no argument vector at all, `E2BIG`,
    /// `ENOMEM`. There may be no environment.
    public mutating func copyIn(
        _ arguments: UserInput, _ environment: UserInput, of space: borrowing Use<AddressSpace>,
        _ context: inout Sleepable
    ) throws(Errno) {
        if arguments.rawValue == 0 { throw .EFAULT }
        argumentCount = try copyInVector(arguments.rawValue, of: space, &context)
        argumentBytes = strings.count
        if environment.rawValue != 0 {
            environmentCount = try copyInVector(environment.rawValue, of: space, &context)
        }
    }

    private mutating func copyInVector(
        _ start: UInt, of space: borrowing Use<AddressSpace>, _ context: inout Sleepable
    ) throws(Errno) -> Int {
        var number = 0
        while true {
            let at = UserInput(truncatingIfNeeded: start &+ UInt(number * 8))
            let pointer = try space.object.fetch(UInt64.self, at, &context)
            if pointer == 0 { return number }
            try strings.appendString(from: UInt(pointer), of: space, &context)
            number += 1
        }
    }

    /// Stock's `exec_shell_imgact`: the first argument goes, and the interpreter, the line's
    /// argument if it has one, and the script's name come in its place. `E2BIG`.
    public mutating func interpret(
        _ interpreter: RawSpan, _ argument: RawSpan, hasArgument: Bool, script: RawSpan
    ) throws(Errno) {
        precondition(skip == 0 && prefix.count == 0, "a script is read for a script")
        // The arguments are there: `execve` without any is refused before.
        var first = 0
        while strings[first] != 0 { first += 1 }
        try prefix.append(interpreter)
        try prefix.append(0)
        if hasArgument {
            try prefix.append(argument)
            try prefix.append(0)
        }
        try prefix.append(script)
        try prefix.append(0)
        if strings.count - (first + 1) + prefix.count > limit { throw .E2BIG }
        skip = first + 1
        argumentCount += hasArgument ? 2 : 1
        argumentBytes += prefix.count - skip
    }
}
