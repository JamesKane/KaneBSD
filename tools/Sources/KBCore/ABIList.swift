// SPDX-License-Identifier: BSD-2-Clause

public struct ParseError: Error, Equatable, CustomStringConvertible {
    public var line: Int
    public var message: String
    public var description: String { "line \(line): \(message)" }
}

/// contract/abi/headers.txt: which of FreeBSD's headers are the contract, and what to
/// generate from them.
public struct ABIList: Equatable, Sendable {
    /// Macros of one header that do not import, written out as typed Swift constants.
    public struct Family: Equatable, Sendable {
        public var name: String
        public var header: String
        public var prefix: String
    }

    /// Headers that become one clang module. Two that give one macro different values must
    /// not be in the same module, or the later one silently wins.
    public struct Module: Equatable, Sendable {
        public var name: String
        public var headers: [String] = []
        public var defines: [String] = []
        /// The header whose error numbers become the foundation's `Errno`.
        public var errnoHeader: String?
        public var families: [Family] = []
        /// Structures whose offsets become Swift numbers for all the ISAs at once.
        public var offsets: [String] = []
        /// Macros that go with them, by header and prefix. An ISA may have none.
        public var numbers: [Family] = []

        /// FreeBSD's headers choose layouts by __FreeBSD__, which a bare-metal target does
        /// not define.
        public func umbrella(safe: [String]) -> String {
            var lines = defines.map { "#define \($0)" }
            if !safe.isEmpty {
                lines.append("/* Declared first, so that plain fields need no `unsafe`. Pointer and union fields still do. */")
            }
            lines += safe.map { "struct __attribute__((swift_attr(\"safe\"))) \($0);" }
            lines += headers.map { "#include <\($0)>" }
            return """
                /*
                 * SPDX-License-Identifier: BSD-2-Clause
                 * Written by `./kb abi` from contract/abi/headers.txt. Do not edit.
                 *
                 * C, because FreeBSD's contract is written in C, and this is where it enters.
                 */
                #pragma once
                /* Some layouts depend on this, and nothing warns when it is missing. */
                #ifndef __FreeBSD__
                #define __FreeBSD__ 16
                #endif

                """ + lines.joined(separator: "\n") + "\n"
        }
    }

    public var modules: [Module] = []
    /// Structures that hold a pointer, and whose plain fields need no `unsafe`. Every module
    /// says so: when two have the structure, Swift uses whichever it met first.
    public var safe: [String] = []
    /// `ioctl` numbers that programs were seen to use, and whose headers are left out.
    public var unnamed: Set<UInt64> = []

    public init(parsing text: String) throws(ParseError) {
        for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let words = line.prefix { $0 != "#" }.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let word = words.first else { continue }
            if word == "module", words.count == 2 {
                modules.append(Module(name: words[1]))
                continue
            }
            if word == "safe", words.count == 2 {
                safe.append(words[1])
                continue
            }
            if word == "unnamed", words.count == 2, words[1].hasPrefix("0x"), let number = UInt64(words[1].dropFirst(2), radix: 16) {
                unnamed.insert(number)
                continue
            }
            guard !modules.isEmpty else { throw ParseError(line: index + 1, message: "no module yet") }
            let last = modules.count - 1
            switch (word, words.count) {
            case ("errno", 2): modules[last].errnoHeader = words[1]
            case ("define", 2): modules[last].defines.append(words[1])
            case ("constants", 4):
                modules[last].families.append(Family(name: words[1], header: words[2], prefix: words[3]))
            case ("offsets", 2): modules[last].offsets.append(words[1])
            case ("numbers", 3): modules[last].numbers.append(Family(name: words[2], header: words[1], prefix: words[2]))
            case (_, 1) where word.hasSuffix(".h"):
                if modules[last].headers.contains(word) { throw ParseError(line: index + 1, message: "\(word) is listed twice") }
                modules[last].headers.append(word)
            default: throw ParseError(line: index + 1, message: "not understood: \(line)")
            }
        }
    }
}

/// The licence of an imported file, as IMPORTS.tsv records it. Nil when it is one that
/// may not be imported, or is not recognised.
public func licence(of text: String) -> String? {
    // A comment's stars and line breaks would split the phrases looked for below.
    let words = text.split { $0.isWhitespace || $0 == "*" || $0 == "/" }.joined(separator: " ")
    let lower = words.lowercased()
    for refused in ["general public license", "gpl-", "common development and distribution", "cddl"]
    where lower.contains(refused) { return nil }
    if let tag = text.split(separator: "\n").first(where: { $0.contains("SPDX-License-Identifier:") }) {
        let value = tag.drop { $0 != ":" }.dropFirst()
        return value.split { $0.isWhitespace || $0 == "*" }.filter { $0 != "/" }.joined(separator: " ")
    }
    if lower.contains("redistribution and use in source and binary forms") {
        if lower.contains("all advertising materials mentioning") { return "BSD-4-Clause (by its text)" }
        if lower.contains("endorse or promote products") { return "BSD-3-Clause (by its text)" }
        return "BSD-2-Clause (by its text)"
    }
    if lower.contains("permission to use, copy, modify") || lower.contains("permission is hereby granted") {
        return "permissive (by its text)"
    }
    if lower.contains("license") || lower.contains("licence") { return nil }
    return "FreeBSD's COPYRIGHT (no text of its own)"
}
