// SPDX-License-Identifier: BSD-2-Clause

/// Writes the files of contract/abi/generated from facts gathered on each ISA. What is the
/// same on every ISA is written once.
public enum ABISources {
    static func heading(_ comment: String) -> String {
        "// SPDX-License-Identifier: BSD-2-Clause\n// Written by `./kb abi` from FreeBSD's sources. Do not edit.\n//\n// \(comment)\n"
    }

    /// Splits keyed lines into those that every ISA has, and the rest of each.
    static func split(_ lines: [ISA: [String]]) -> (common: [String], rest: [(isa: ISA, lines: [String])]) {
        let sets = lines.mapValues { Set($0) }
        let isCommon = { (line: String) in sets.values.allSatisfy { $0.contains(line) } }
        let first = lines.min { $0.key.rawValue < $1.key.rawValue }?.value ?? []
        return (first.filter(isCommon), ISA.allCases.compactMap { isa in
            let own = (lines[isa] ?? []).filter { !isCommon($0) }
            return own.isEmpty ? nil : (isa, own)
        })
    }

    // MARK: Layouts

    public static func layout(_ records: [ISA: RecordLayouts], of module: String) -> String {
        let lines = records.mapValues { layouts in
            layouts.records.sorted { $0.name < $1.name }.flatMap { record -> [String] in
                let name = record.name
                return ["RECORD(\(name), \(record.size), \(record.alignment));"]
                    + record.fields.map { "FIELD(\(name), \($0.name), \($0.offset));" }
            }
        }
        let (common, rest) = split(lines)
        var text = """
            /*
             * SPDX-License-Identifier: BSD-2-Clause
             * Written by `./kb abi` from FreeBSD's sources. Do not edit.
             *
             * C, because the compiler must check these before any Swift is built. The numbers
             * were computed for FreeBSD's own target, and are checked here for ours.
             */
            #include "\(module)/abi.h"

            #define RECORD(type, size, alignment) \\
            	static_assert(sizeof(type) == size && alignof(type) == alignment, #type)
            #define FIELD(type, field, offset) \\
            	static_assert(__builtin_offsetof(type, field) == offset, #type "." #field)


            """ + common.joined(separator: "\n") + "\n"
        for (isa, lines) in rest {
            text += "\n#ifdef \(isa.compilerMacro)\n\(lines.joined(separator: "\n"))\n#endif\n"
        }
        return text
    }

    // MARK: Constants

    /// "sys/ttycom.h" gives TTYCOM.
    public static func namespace(ofHeader header: String) -> String {
        let file = header.split(separator: "/").last ?? ""
        return file.dropLast(2).uppercased()
    }

    static func constants(_ values: [ISA: [(name: String, value: UInt64)]], _ line: (String, UInt64) -> String) -> [String] {
        let (common, rest) = split(values.mapValues { $0.map { line($0.name, $0.value) } })
        return common.map { "    \($0)" } + rest.flatMap { isa, lines in
            ["    #if arch(\(isa.swiftName))"] + lines.map { "    \($0)" } + ["    #endif"]
        }
    }

    static func hex(_ value: UInt64) -> String { "0x" + String(value, radix: 16) }

    /// `values` is by header, then by ISA.
    public static func ioctls(_ values: [String: [ISA: [(name: String, value: UInt64)]]]) -> String {
        heading("Numbers repeat between devices, so each header has a namespace of its own.")
            + values.sorted { $0.key < $1.key }.map { header, values in
                "\n/// \(header)\npublic enum \(namespace(ofHeader: header)) {\n"
                    + constants(values) { "public static var \($0): Ioctl { Ioctl(rawValue: \(hex($1))) }" }.joined(separator: "\n")
                    + "\n}\n"
            }.joined()
    }

    public static func families(_ values: [(family: ABIList.Family, values: [ISA: [(name: String, value: UInt64)]])]) -> String {
        heading("Macros that hold a cast or a call, which Swift does not import, or whose header is left out.")
            + values.map { family, values in
                "\n/// \(family.header)\npublic enum \(family.name) {\n"
                    + constants(values) { "public static var \($0): UInt64 { \(hex($1)) }" }.joined(separator: "\n")
                    + "\n}\n"
            }.joined()
    }

    // MARK: A frame's offsets

    /// One namespace for each ISA, all of them compiled everywhere, so that the tests of the
    /// build machine check the frames of all three.
    public static func offsets(
        _ structures: [ISA: [RecordLayouts.Record]], _ numbers: [ISA: [(name: String, value: UInt64)]]
    ) -> String {
        var text = heading("FreeBSD's offsets and numbers for a signal's frame, of each ISA.")
        for isa in ISA.allCases {
            text += "\npublic enum \(isa.layoutName) {\n"
            for record in (structures[isa] ?? []).sorted(by: { $0.name < $1.name }) {
                text += "    public enum \(record.name.split(separator: " ").last!) {\n"
                text += "        public static var size: UInt64 { \(record.size) }\n"
                for field in record.fields {
                    text += "        public static var \(escaped(field.name)): UInt64 { \(field.offset) }\n"
                }
                text += "    }\n"
            }
            for (name, value) in (numbers[isa] ?? []).sorted(by: { $0.name < $1.name }) {
                text += "    public static var \(name): UInt64 { \(hex(value)) }\n"
            }
            text += "}\n"
        }
        return text
    }

    // MARK: System calls

    static let keywords: Set<String> = [
        "break", "in", "is", "as", "for", "var", "let", "func", "self", "default", "case", "class", "struct",
        "enum", "protocol", "operator", "init", "repeat", "where", "switch", "return", "import", "extension",
        "if", "else", "while", "do", "continue", "true", "false", "nil", "static", "internal", "public", "private",
    ]
    static func escaped(_ name: String) -> String { keywords.contains(name) ? "`\(name)`" : name }

    /// Swift imports most of C's typedefs under their own names. These differ.
    static let scalars = [
        "int": "Int32", "u_int": "UInt32", "unsigned int": "UInt32", "unsigned": "UInt32", "long": "Int",
        "u_long": "UInt", "size_t": "UInt", "ssize_t": "Int", "intptr_t": "Int", "uintptr_t": "UInt",
        "int64_t": "Int64", "uint64_t": "UInt64", "uint32_t": "UInt32", "int32_t": "Int32",
        "idtype_t": "UInt32",  // an enum in C
    ]

    static func swiftType(_ argument: SyscallTable.Argument) -> String {
        guard argument.isPointer else { return scalars[argument.type] ?? argument.type }
        return switch argument.direction {
        case .input: "UserInput"
        case .output: "UserOutput"
        case .both: "UserInOut"
        case .none: "UserAddress"
        }
    }

    /// Calls kept for programs older than `oldest` are left out (charter D4).
    public static func syscalls(_ table: SyscallTable, oldest: Int) -> String {
        let entries = table.entries.filter { ($0.compatibility ?? oldest) >= oldest }
        func property(_ name: String, _ type: String, default other: String, comment: String,
                      _ groups: [(String, [SyscallTable.Entry])]) -> String {
            var text = "\n    /// \(comment)\n    public var \(name): \(type) {\n        switch self {\n"
            for (value, members) in groups where !members.isEmpty {
                var line = "        case"
                for (index, member) in members.enumerated() {
                    let word = " .\(member.symbol)" + (index + 1 < members.count ? "," : ":")
                    if line.count + word.count > 110 { text += line + "\n"; line = "            " }
                    line += word
                }
                text += "\(line)\n            \(value)\n"
            }
            // Swift warns of a `default` that nothing is left for.
            let covered = groups.reduce(0) { $0 + $1.1.count }
            if covered < entries.count { text += "        default: \(other)\n" }
            return text + "        }\n    }\n"
        }
        var text = heading("From sys/kern/syscalls.master, back to the calls kept for FreeBSD \(oldest).")
        text += "import CFreeBSD\nimport KernelFoundation\n\npublic enum Syscall: UInt16 {\n"
        text += entries.map { "    case \(escaped($0.symbol)) = \($0.number)\n" }.joined()
        text += property("isAllowedInCapabilityMode", "Bool", default: "false",
                         comment: "Whether a program in Capsicum's capability mode may make this call.",
                         [("true", entries.filter { $0.flags.contains("CAPENABLED") })])
        text += property("compatibleRelease", "UInt8?", default: "nil",
                         comment: "The last release whose programs use this call. Nil for one that is current.",
                         Dictionary(grouping: entries.filter { $0.compatibility != nil }, by: { $0.compatibility! })
                            .sorted { $0.key < $1.key }.map { ("\($0.key)", $0.value) })
        text += property("auditEvent", "Int32", default: "AUE_NULL", comment: "The audit event it is recorded as.",
                         Dictionary(grouping: entries.filter { $0.audit != "AUE_NULL" }, by: { $0.audit })
                            .sorted { $0.key < $1.key }.map { ($0.key, $0.value) })
        text += property("name", "StaticString", default: "\"\"", comment: "Its name, for the log.",
                         entries.map { ("\"\($0.symbol)\"", [$0]) })
        text += property("argumentCount", "Int", default: "0", comment: "How many arguments it takes, one word each.",
                         Dictionary(grouping: entries.filter { !$0.arguments.isEmpty }, by: { $0.arguments.count })
                            .sorted { $0.key < $1.key }.map { ("\($0.key)", $0.value) })
        // Those left out here are numbers of FreeBSD's too.
        let size = (table.entries.map(\.number).max() ?? -1) + 1
        text += "\n    /// One past the last number in FreeBSD's table: stock's `SYS_MAXSYSCALL`.\n"
        text += "    public static var tableSize: UInt32 { \(size) }\n"
        text += "}\n"
        for entry in entries where !entry.arguments.isEmpty {
            text += "\npublic struct \(entry.symbol)_arguments {\n"
            for argument in entry.arguments {
                text += "    public let \(escaped(argument.name)): \(swiftType(argument))"
                text += argument.isPointer ? "  // \(argument.type)\n" : "\n"
            }
            text += "    public init(_ words: borrowing SyscallWords) {\n"
            for (index, argument) in entry.arguments.enumerated() {
                text += "        self.\(argument.name) = \(swiftType(argument))(truncatingIfNeeded: words[\(index)])\n"
            }
            text += "    }\n}\n"
        }
        return text
    }
}

extension ABISources {
    /// The errors in the header's order. A name whose number came before is another name for it.
    public static func errno(_ errors: [(name: String, value: UInt64)], header: String) -> String {
        var names: [UInt64: String] = [:]
        var cases = "", others = "", texts = ""
        for (name, value) in errors {
            if let first = names[value] {
                others += "    public static var \(name): Errno { .\(first) }\n"
                continue
            }
            names[value] = name
            cases += "    case \(name) = \(value)\n"
            texts += "        case .\(name): \"\(name)\"\n"
        }
        return heading("FreeBSD's error numbers, from \(header).") + """

            /// Why something failed, as a program sees it. There is no zero: success is not an error.
            /// The negative numbers of FreeBSD's kernel are not errors, and are not here.
            public enum Errno: Int32, Error {
            \(cases)
            \(others)
                public var name: StaticString {
                    switch self {
            \(texts)        }
                }
            }

            """
    }
}

extension ISA {
    var compilerMacro: String {
        switch self {
        case .amd64: "__x86_64__"
        case .arm64: "__aarch64__"
        case .riscv64: "__riscv"
        }
    }
    var layoutName: String {
        switch self {
        case .amd64: "AMD64Layout"
        case .arm64: "ARM64Layout"
        case .riscv64: "RISCV64Layout"
        }
    }
    var swiftName: String {
        switch self {
        case .amd64: "x86_64"
        case .arm64: "arm64"
        case .riscv64: "riscv64"
        }
    }
}
