// SPDX-License-Identifier: BSD-2-Clause

/// One file of tests/probes. Its README describes the directives.
public struct Probe: Equatable, Sendable {
    public enum Expectation: Equatable, Sendable {
        case compiles
        case error(String)
        case crash
    }

    public enum Check: Equatable, Sendable {
        case symbol(String)
        case assembly(function: String, text: String, present: Bool)
    }

    /// Where a directive applies. An empty list means everywhere.
    public struct Scope: Equatable, Sendable {
        public var isas: [ISA] = []
        public var levels: [Optimisation] = []

        public func covers(_ isa: ISA, _ level: Optimisation) -> Bool {
            (isas.isEmpty || isas.contains(isa)) && (levels.isEmpty || levels.contains(level))
        }
        var isLimited: Bool { !(isas.isEmpty && levels.isEmpty) }
    }

    public struct Scoped<Value: Equatable & Sendable>: Equatable, Sendable {
        public var scope: Scope
        public var value: Value
    }

    public struct ParseError: Error, Equatable, CustomStringConvertible {
        public var line: Int
        public var description: String
    }

    public private(set) var claim = ""
    public private(set) var expectations: [Scoped<Expectation>] = []
    public private(set) var checks: [Scoped<Check>] = []

    public func expectation(_ isa: ISA, _ level: Optimisation) -> Expectation {
        let matching = expectations.filter { $0.scope.covers(isa, level) }
        return (matching.first { $0.scope.isLimited } ?? matching.first)?.value ?? .compiles
    }

    public func checks(_ isa: ISA, _ level: Optimisation) -> [Check] {
        checks.filter { $0.scope.covers(isa, level) }.map(\.value)
    }

    public init(parsing source: String) throws(ParseError) {
        for (index, line) in source.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            guard line.hasPrefix("// "), let colon = line.firstIndex(of: ":") else { continue }
            var key = line[line.index(line.startIndex, offsetBy: 3)..<colon]
            let value = line[line.index(after: colon)...].trimmed
            func fail(_ text: String) -> ParseError { ParseError(line: index + 1, description: text) }

            var scope = Scope()
            if let bracket = key.firstIndex(of: "["), key.last == "]" {
                for word in key[key.index(after: bracket)...].dropLast().split(separator: ",") {
                    if let isa = ISA(rawValue: word.trimmed) {
                        scope.isas.append(isa)
                    } else if let level = Optimisation(rawValue: word.trimmed) {
                        scope.levels.append(level)
                    } else {
                        throw fail("'\(word)' is neither an ISA nor an optimisation level")
                    }
                }
                key = key[..<bracket]
            }

            switch key {
            case "claim": claim = value
            case "expect":
                let expected: Expectation
                if value == "compiles" {
                    expected = .compiles
                } else if value == "crash" {
                    expected = .crash
                } else if value.hasPrefix("error ") {
                    expected = .error(value.dropFirst(6).trimmed)
                } else {
                    throw fail("expect takes 'compiles', 'crash' or 'error <text>'")
                }
                expectations.append(Scoped(scope: scope, value: expected))
            case "symbol":
                guard !value.isEmpty else { throw fail("\(key) needs a name") }
                checks.append(Scoped(scope: scope, value: .symbol(value)))
            case "asm", "no-asm":
                let words = value.split(separator: " ", maxSplits: 1)
                guard words.count == 2 else { throw fail("\(key) needs a function and a text") }
                checks.append(Scoped(scope: scope, value: .assembly(
                    function: String(words[0]), text: words[1].trimmed, present: key == "asm")))
            case "SPDX-License-Identifier": break
            // A misspelt directive would otherwise check nothing and pass.
            default:
                if !key.contains(" ") { throw fail("unknown directive '\(key)'") }
            }
        }
        if claim.isEmpty { throw ParseError(line: 1, description: "there is no '// claim:' line") }
    }
}

extension StringProtocol {
    var trimmed: String {
        String(drop { $0.isWhitespace }.reversed().drop { $0.isWhitespace }.reversed())
    }
}
