// SPDX-License-Identifier: BSD-2-Clause

/// FreeBSD's sys/kern/syscalls.master.
public struct SyscallTable: Sendable {
    public struct Argument: Equatable, Sendable {
        public enum Direction: String, Sendable { case none, input, output, both }
        public var name: String
        /// Without its annotations: "const char *".
        public var type: String
        public var direction: Direction
        public var isPointer: Bool { type.hasSuffix("*") || type == "caddr_t" }
    }

    public struct Entry: Equatable, Sendable {
        public var number: Int
        public var audit: String
        public var flags: Set<String>
        public var name: String
        public var arguments: [Argument]

        /// The release whose programs still use this call, for a call that has been replaced.
        /// 0 for those from before FreeBSD.
        public var compatibility: Int? {
            for flag in flags where flag.hasPrefix("COMPAT") { return Int(flag.dropFirst(6)) ?? 0 }
            return nil
        }
        /// As in sys/syscall.h, without SYS_.
        public var symbol: String { compatibility.map { "freebsd\($0)_\(name)" } ?? name }
    }

    /// Every entry with a prototype, but for the two that take another call's number.
    public private(set) var entries: [Entry] = []

    public init(parsing text: String) throws(ParseError) {
        var open: (line: Int, head: [String], body: String)?
        for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            if let entry = open {
                if line.drop(while: \.isWhitespace).hasPrefix("}") {
                    open = nil
                    let flags = Set(entry.head[2].split(separator: "|").map(String.init))
                    if flags.contains("SYSMUX") { continue }
                    guard let number = Int(entry.head[0]) else {
                        throw ParseError(line: entry.line, message: "'\(entry.head[0])' is not a number")
                    }
                    let (name, arguments) = try Self.prototype(entry.body, line: entry.line)
                    entries.append(Entry(number: number, audit: entry.head[1], flags: flags, name: name, arguments: arguments))
                } else {
                    open!.body += " " + line
                }
            } else if line.first?.isNumber == true {
                let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
                guard words.count >= 3 else { throw ParseError(line: index + 1, message: "too few columns") }
                if words.last == "{" { open = (index + 1, words, "") }
            }
        }
        if let open { throw ParseError(line: open.line, message: "the entry does not end") }
    }

    private static func prototype(_ text: String, line: Int) throws(ParseError) -> (String, [Argument]) {
        let words = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let start = words.firstIndex(of: "("), let end = words.lastIndex(of: ")"), start < end else {
            throw ParseError(line: line, message: "no prototype")
        }
        let name = words[..<start].split { $0 == " " || $0 == "*" }.last.map(String.init) ?? ""
        var arguments: [Argument] = []
        var depth = 0
        for part in words[words.index(after: start)..<end].split(whereSeparator: { character in
            if character == "(" { depth += 1 } else if character == ")" { depth -= 1 }
            return character == "," && depth == 0
        }) {
            if let argument = try argument(part, line: line) { arguments.append(argument) }
        }
        return (name, arguments)
    }

    private static func argument(_ text: Substring, line: Int) throws(ParseError) -> Argument? {
        var direction = Argument.Direction.none
        var kept: [Substring] = []
        var rest = text.drop { $0 == " " }
        while !rest.isEmpty {
            var depth = 0
            let word = rest.prefix { character in
                if character == "(" { depth += 1 } else if character == ")" { depth -= 1 }
                return character != " " || depth > 0
            }
            rest = rest.dropFirst(word.count).drop { $0 == " " }
            if word.hasPrefix("_Inout_") { direction = .both
            } else if word.hasPrefix("_In_") { direction = .input
            } else if word.hasPrefix("_Out_") { direction = .output
            } else if !word.hasPrefix("_Contains_") { kept.append(word) }
        }
        if kept.isEmpty || kept == ["void"] { return nil }  // fhlinkat ends its list with a comma
        var declaration = kept.joined(separator: " ")
        if declaration.hasSuffix("[]") { declaration = String(declaration.dropLast(2)); direction = direction == .none ? .input : direction }
        let name = String(declaration.reversed().prefix { $0 == "_" || $0.isLetter || $0.isNumber }.reversed())
        let type = String(declaration.dropLast(name.count).reversed().drop { $0 == " " }.reversed())
        guard !name.isEmpty, !type.isEmpty, !type.contains("(") else {
            throw ParseError(line: line, message: "cannot read the argument '\(text)'")
        }
        return Argument(name: name, type: type, direction: direction)
    }

    /// What differs between this table and the text of FreeBSD's sys/syscall.h.
    public func differences(fromHeader text: String) -> [String] {
        var header: [String: Int] = [:]
        for line in text.split(separator: "\n") {
            let words = line.split(whereSeparator: \.isWhitespace)
            guard words.count == 3, words[0] == "#define", words[1].hasPrefix("SYS_"), let number = Int(words[2]),
                  words[1] != "SYS_MAXSYSCALL", words[1] != "SYS_syscall", words[1] != "SYS___syscall" else { continue }
            header[String(words[1].dropFirst(4))] = number
        }
        // The header leaves the oldest calls out: they have no name for a program to use.
        let ours = Dictionary(entries.map { ($0.symbol, $0.number) }, uniquingKeysWith: { first, _ in first })
        return header.filter { ours[$0.key] != $0.value }.map { "\($0.key) is \($0.value) in the header" }.sorted()
            + entries.filter { ($0.compatibility ?? 99) >= 14 && header[$0.symbol] != $0.number }
                .map { "\($0.symbol) (\($0.number)) is not in the header" }
    }
}
