// SPDX-License-Identifier: BSD-2-Clause

/// The macros in the output of `clang -E -dD`, with the header that defined each.
public struct MacroDump: Sendable {
    public struct Macro: Equatable, Sendable {
        public var name: String
        public var value: String
        /// As the compiler was given it: ".../sys/ttycom.h".
        public var file: String
    }

    public private(set) var macros: [Macro] = []

    public init(parsing text: String) {
        var file = ""
        var latest: [String: Macro] = [:]
        var order: [String] = []
        for line in text.split(separator: "\n") where line.first == "#" {
            if line.hasPrefix("# ") {
                let parts = line.split(separator: "\"", omittingEmptySubsequences: false)
                if parts.count >= 3 { file = String(parts[1]) }
            } else if line.hasPrefix("#define ") {
                let rest = line.dropFirst(8)
                let name = rest.prefix { $0 == "_" || $0.isLetter || $0.isNumber }
                let value = rest.dropFirst(name.count)
                guard value.first == " " else { continue }  // no value, or it has parameters
                if latest[String(name)] == nil { order.append(String(name)) }
                latest[String(name)] = Macro(name: String(name), value: String(value.dropFirst()), file: file)
            } else if line.hasPrefix("#undef ") {
                latest[String(line.dropFirst(7))] = nil
            }
        }
        macros = order.compactMap { latest[$0] }
    }

    public static func isIoctl(_ macro: Macro) -> Bool {
        !macro.name.hasPrefix("_")
            && ["_IO(", "_IOR(", "_IOW(", "_IOWR(", "_IOWINT(", "_IOC("].contains { macro.value.hasPrefix($0) }
    }
}

/// The structures in the output of clang's -fdump-record-layouts-complete, and their
/// fields, bit-fields left out.
///
/// Only the names are taken from it. Clang writes this before it has read a `__packed` at
/// the end of a structure, so its numbers can be wrong. The caller asks the compiler.
public struct RecordLayouts: Sendable {
    public struct Record: Equatable, Sendable {
        /// "struct stat". For a structure that has only a typedef's name, clang writes the same.
        public var name: String
        public var size = 0
        public var alignment = 0
        public var fields: [Field] = []
    }

    public struct Field: Equatable, Sendable {
        public var name: String
        public var offset = 0
    }

    public var records: [Record] = []

    public init(records: [Record]) { self.records = records }

    public init(parsing text: String) {
        var current: Record?
        // Fields of an unnamed member belong to the structure around it. This is the
        // depth of the fields that count: one, plus the unnamed members we are inside.
        var transparent: Set<Int> = [1]
        for line in text.split(separator: "\n") {
            guard let bar = line.firstIndex(of: "|") else { continue }
            let offset = line[..<bar].filter { !$0.isWhitespace }
            let rest = line[line.index(after: bar)...].dropFirst()
            let depth = rest.prefix { $0 == " " }.count / 2
            let body = rest.drop { $0 == " " }
            if offset.isEmpty {
                if body.hasPrefix("[sizeof="), let record = current { records.append(record) }
                current = nil
            } else if depth == 0 {
                current = body.contains("(") ? nil : Record(name: String(body))
                transparent = [1]
            } else {
                transparent = transparent.filter { $0 <= depth }
                guard transparent.contains(depth) else { continue }
                // An unnamed member is a type and a trailing blank, with no name after it.
                if body.last == " " {
                    transparent.insert(depth + 1)
                } else if !offset.contains(":"), let name = body.split(separator: " ").last {  // else a bit-field
                    current?.fields.append(Field(name: String(name)))
                }
            }
        }
    }
}
