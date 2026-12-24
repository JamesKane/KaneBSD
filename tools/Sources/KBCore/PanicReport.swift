// SPDX-License-Identifier: BSD-2-Clause

/// What our kernel wrote when it panicked (foundation/Panic.swift).
public struct PanicReport: Equatable, Sendable {
    public static let end = "KaneBSD: stopped after a panic"
    public static let nested = "panic during a panic, halting"

    /// The report's whole lines, from its first one.
    public var lines: [String]
    /// Whether the kernel got to the end of it.
    public var isComplete: Bool

    /// Nil while the console holds no panic.
    public init?(console: String) {
        // Without the last piece: its line may still be arriving.
        let all = console.split(separator: "\n", omittingEmptySubsequences: false).dropLast()
        guard let first = all.firstIndex(where: { $0.hasPrefix("panic: ") || $0 == Self.nested[...] }) else { return nil }
        let rest = all[first...]
        let last = rest.firstIndex { $0 == Self.end[...] || $0 == Self.nested[...] }
        lines = rest[...(last ?? rest.index(before: rest.endIndex))].map(String.init)
        isComplete = last != nil
    }

    /// The return address on a line of the backtrace, or nil on any other line.
    private static func address(_ line: String) -> UInt64? {
        line.hasPrefix("    0x") ? UInt64(line.dropFirst(6), radix: 16) : nil
    }

    /// What to look up for each line of the backtrace: the last byte of the call, which is
    /// before the address that it returns to. The call may be the last thing in a function.
    public var calls: [UInt64] {
        lines.compactMap { Self.address($0).map { $0 &- 1 } }
    }

    /// The report, with what is at each address of `calls` written beside it. `places` has
    /// an entry for each of them, in order: the function, and those it was inlined into.
    public func symbolised(_ places: [[String]]) -> String {
        var next = places.makeIterator()
        return lines.map { line in
            guard Self.address(line) != nil, let names = next.next(), !names.isEmpty else { return line }
            return "\(line)  \(names.joined(separator: "\n                        inlined into "))"
        }.joined(separator: "\n")
    }
}

/// A function and the place in its source, from llvm-symbolizer.
public struct SymbolPlace: Equatable, Sendable {
    /// The symbol's name, mangled. "??" when nothing is there.
    public var function: String
    /// "file:line", or nil when nothing says which. Code that the compiler made has line 0.
    public var location: String?

    public init(function: String, location: String?) {
        self.function = function
        self.location = location
    }

    /// The output of llvm-symbolizer: for each address, pairs of a function and a
    /// "file:line:column", and then an empty line.
    public static func parse(_ output: String) -> [[SymbolPlace]] {
        var all: [[SymbolPlace]] = []
        var places: [SymbolPlace] = []
        var function: Substring?
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.isEmpty {
                if !places.isEmpty { all.append(places) }
                places = []
                function = nil
            } else if let name = function {
                // Without the column. A file's name may hold colons of its own.
                let parts = line.split(separator: ":", omittingEmptySubsequences: false).dropLast()
                let isKnown = !line.hasPrefix("??") && parts.last != "0"
                places.append(SymbolPlace(function: String(name), location: isKnown ? parts.joined(separator: ":") : nil))
                function = nil
            } else {
                function = line
            }
        }
        if !places.isEmpty { all.append(places) }
        return all
    }
}
