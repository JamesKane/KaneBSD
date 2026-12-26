// SPDX-License-Identifier: BSD-2-Clause
import Foundation
import KBCore

/// Imports FreeBSD's headers and writes what is generated from them (docs/lld/abi-import.md).
struct ABI {
    static let directory = "contract/abi"
    static let imports = "IMPORTS.tsv"
    /// The lowest layer uses it, and may not import the contract.
    static let errno = "foundation/generated/Errno.swift"
    /// Of the signal's frame, which is built and checked for every ISA on any.
    static let layouts = "contract/program/generated/SignalLayouts.swift"
    /// The oldest release whose programs run (charter D4).
    static let oldestRelease = 14

    private let list: ABIList
    private let revision: String
    private let clang: String
    private let source = URL(fileURLWithPath: FreeBSD.source).resolvingSymlinksInPath().path

    init() throws {
        do {
            list = try ABIList(parsing: String(contentsOfFile: "\(Self.directory)/headers.txt", encoding: .utf8))
        } catch let error as ParseError { throw Failure(message: "\(Self.directory)/headers.txt, \(error)") }
        revision = try FreeBSD(.amd64).revision
        try FreeBSD(.amd64).checkSource()
        clang = URL(fileURLWithPath: try ProbeRunner.command(for: .amd64)[0]).deletingLastPathComponent().path + "/clang"
    }

    /// Writes the files, and removes those that no longer belong.
    func write() throws {
        let wanted = try files()
        let manager = FileManager.default
        for path in try existing() where wanted[path] == nil { try manager.removeItem(atPath: path) }
        for (path, data) in wanted where manager.contents(atPath: path) != data {
            let parent = (path as NSString).deletingLastPathComponent
            if !parent.isEmpty { try manager.createDirectory(atPath: parent, withIntermediateDirectories: true) }
            try data.write(to: URL(fileURLWithPath: path))
        }
        print("abi: \(wanted.count) files, \(wanted.values.reduce(0) { $0 + $1.count } / 1024) KiB")
    }

    /// Fails when a file is not what `write` would make it.
    func check() throws {
        let wanted = try files()
        let stale = wanted.filter { FileManager.default.contents(atPath: $0.key) != $0.value }.keys
            + (try existing().filter { wanted[$0] == nil })
        if !stale.isEmpty {
            throw Failure(message: "not what `./kb abi` writes from \(FreeBSD.source):\n  " + stale.sorted().joined(separator: "\n  "))
        }
        print("abi: \(wanted.count) files are as generated")
    }

    private func existing() throws -> [String] {
        try ["\(Self.directory)/freebsd", "\(Self.directory)/generated", "foundation/generated",
         (Self.layouts as NSString).deletingLastPathComponent].flatMap { root -> [String] in
            guard let paths = FileManager.default.enumerator(atPath: root) else { return [] }
            return paths.compactMap { $0 as? String }.map { "\(root)/\($0)" }.filter {
                var isDirectory: ObjCBool = false
                return FileManager.default.fileExists(atPath: $0, isDirectory: &isDirectory) && !isDirectory.boolValue
            }
        }
    }

    // MARK: Gathering

    /// What one module holds on one ISA.
    private struct Facts: Sendable {
        var headers: [String]
        var layouts: RecordLayouts
        var macros: [MacroDump.Macro]
        var values: [String: UInt64]
    }

    private func files() throws -> [String: Data] {
        var files: [String: Data] = [:]
        func add(_ path: String, _ text: String) { files["\(Self.directory)/\(path)"] = Data(text.utf8) }

        for isa in ISA.allCases { try link(isa) }
        var headers: Set<String> = ["COPYRIGHT"]
        var ioctls: [String: [ISA: [(name: String, value: UInt64)]]] = [:]
        for module in list.modules {
            var facts: [ISA: Facts] = [:]
            for isa in ISA.allCases { facts[isa] = try gather(module, isa) }
            headers.formUnion(facts.values.flatMap(\.headers))
            add("include/\(module.name)/abi.h", module.umbrella(safe: list.safe))
            add("generated/layout-\(module.name).c", ABISources.layout(facts.mapValues(\.layouts), of: module.name))
            ioctls.merge(try self.ioctls(facts)) { first, _ in first }  // the same header, so the same
            if let header = module.errnoHeader { files[Self.errno] = Data(try errno(facts, header).utf8) }
            if !module.offsets.isEmpty { files[Self.layouts] = Data(try offsets(module, facts).utf8) }
            if module.families.isEmpty { continue }
            add("generated/Constants-\(module.name).swift", ABISources.families(module.families.map { family in
                (family, facts.mapValues { facts in
                    facts.macros.filter { belongs($0, to: family) }.map { ($0.name, facts.values[$0.name]!) }
                })
            }))
        }
        let names = Dictionary(grouping: ioctls.keys, by: ABISources.namespace(ofHeader:))
        if let clash = names.first(where: { $0.value.count > 1 }) {
            throw Failure(message: "\(clash.value.sorted().joined(separator: " and ")) both become \(clash.key)")
        }
        try checkMeasured(against: Set(ioctls.values.flatMap(\.values).flatMap { $0.map { $0.value & 0xffff_ffff } }))
        add("generated/Ioctls.swift", ABISources.ioctls(ioctls))
        add("generated/Syscalls.swift", ABISources.syscalls(try syscalls(), oldest: Self.oldestRelease))

        var rows = ""
        for header in headers.sorted() {
            guard let data = FileManager.default.contents(atPath: "\(source)/\(header)") else {
                throw Failure(message: "cannot read \(FreeBSD.source)/\(header)")
            }
            guard let licence = licence(of: String(decoding: data, as: UTF8.self)) else {
                throw Failure(message: "\(header) has a licence that may not be imported, or that is not recognised")
            }
            let path = "\(Self.directory)/freebsd/\(header)"
            files[path] = data
            rows += "\(path)\tfreebsd-src/\(header)\t\(revision)\t\(licence)\n"
        }
        files[Self.imports] = Data(try importTable(with: rows).utf8)
        return files
    }

    /// Every `ioctl` that a program was seen to use has a name, or is listed as left out.
    private func checkMeasured(against named: Set<UInt64>) throws {
        var measured: Set<UInt64> = []
        for isa in ISA.allCases {
            for file in ["ioctl", "ioctl-failed"] {
                let text = try String(contentsOfFile: "docs/contract/\(isa)/\(file).txt", encoding: .utf8)
                measured.formUnion(text.split(separator: "\n").compactMap { UInt64($0.dropFirst(2).prefix(8), radix: 16) })
            }
        }
        let wrong = measured.subtracting(named).symmetricDifference(list.unnamed)
        if !wrong.isEmpty {
            throw Failure(message: "headers.txt must list as `unnamed` exactly the measured ioctls with no name. Look at "
                + wrong.sorted().map { "0x" + String($0, radix: 16) }.joined(separator: ", "))
        }
    }

    private func syscalls() throws -> SyscallTable {
        let master = try String(contentsOfFile: "\(source)/sys/kern/syscalls.master", encoding: .utf8)
        let table: SyscallTable
        do { table = try SyscallTable(parsing: master) } catch { throw Failure(message: "syscalls.master, \(error)") }
        let differences = table.differences(fromHeader: try String(contentsOfFile: "\(source)/sys/sys/syscall.h", encoding: .utf8))
        if !differences.isEmpty { throw Failure(message: "syscalls.master and syscall.h disagree:\n" + differences.joined(separator: "\n")) }
        return table
    }

    /// The rows of other imports stay as they are.
    private func importTable(with rows: String) throws -> String {
        let heading = "path\tsource\tcommit\tlicence"
        let old = (try? String(contentsOfFile: Self.imports, encoding: .utf8)) ?? ""
        let others = old.split(separator: "\n").filter { !$0.hasPrefix("\(Self.directory)/freebsd/") && $0 != heading }
        return ([Substring(heading)] + others).joined(separator: "\n") + "\n" + rows
    }

    private func belongs(_ macro: MacroDump.Macro, to family: ABIList.Family) -> Bool {
        macro.name.hasPrefix(family.prefix) && macro.file.hasSuffix("/" + family.header)
    }

    private func isError(_ macro: MacroDump.Macro, _ header: String?) -> Bool {
        guard let header, macro.file.hasSuffix("/" + header) else { return false }
        return macro.name.hasPrefix("E") && macro.name != "ELAST"  // a bound, and no error
    }

    private func errno(_ facts: [ISA: Facts], _ header: String) throws -> String {
        let lists = ISA.allCases.map { isa in
            facts[isa]!.macros.filter { isError($0, header) }.map { ($0.name, facts[isa]!.values[$0.name]!) }
                .filter { Int64(bitPattern: $0.1) > 0 }
        }
        guard let first = lists.first, !first.isEmpty, lists.allSatisfy({ $0.elementsEqual(first, by: ==) }) else {
            throw Failure(message: "\(header) has no errors, or not the same on every ISA")
        }
        return ABISources.errno(first, header: header)
    }

    private func offsets(_ module: ABIList.Module, _ facts: [ISA: Facts]) throws -> String {
        var records: [ISA: [RecordLayouts.Record]] = [:]
        var numbers: [ISA: [(name: String, value: UInt64)]] = [:]
        var found: Set<String> = []
        for (isa, facts) in facts {
            records[isa] = facts.layouts.records.filter { module.offsets.contains(String($0.name.split(separator: " ").last!)) }
            found.formUnion(records[isa]!.map { String($0.name.split(separator: " ").last!) })
            numbers[isa] = facts.macros.filter { macro in module.numbers.contains { belongs(macro, to: $0) } }
                .map { ($0.name, facts.values[$0.name]!) }
        }
        let missing = module.offsets.filter { !found.contains($0) }
        if !missing.isEmpty { throw Failure(message: "no ISA has a structure \(missing.joined(separator: ", "))") }
        return ABISources.offsets(records, numbers)
    }

    private func ioctls(_ facts: [ISA: Facts]) throws -> [String: [ISA: [(name: String, value: UInt64)]]] {
        var result: [String: [ISA: [(name: String, value: UInt64)]]] = [:]
        for (isa, facts) in facts {
            for macro in facts.macros where MacroDump.isIoctl(macro) {
                result[try relative(macro.file, isa), default: [:]][isa, default: []].append((macro.name, facts.values[macro.name]!))
            }
        }
        return result
    }

    private func gather(_ module: ABIList.Module, _ isa: ISA) throws -> Facts {
        let flags = try flags(isa)
        let work = "build/\(isa)/abi-source"
        let umbrella = "\(work)/abi.h"
        try module.umbrella(safe: list.safe).write(toFile: umbrella, atomically: true, encoding: .utf8)
        func run(_ arguments: [String], _ flags: [String]) throws -> String {
            let result = try capture(clang, flags + ["-Wno-everything", "-x", "c"] + arguments)
            guard result.succeeded else { throw Failure(message: "\(module.name), \(isa): \(result.output.prefix(4000))") }
            return result.output
        }

        _ = try run(["-Werror=macro-redefined", "-fsyntax-only", umbrella], flags.ours)

        var headers: Set<String> = []
        let words = try run(["-M", umbrella], flags.ours).replacingOccurrences(of: "\\\n", with: " ").split(whereSeparator: \.isWhitespace)
        for word in words.dropFirst(2) {
            let path = URL(fileURLWithPath: String(word)).resolvingSymlinksInPath().path
            if path.contains("/lib/clang/") { continue }  // the compiler's own
            headers.insert(try relative(path, isa))
        }

        // For the constants only, the headers they are in join the module's.
        let constants = "\(work)/constants.h"
        let others = (module.families + module.numbers).map(\.header).reduce(into: [String]()) {
            // <machine/...> is there on every ISA, but not every header in it.
            if !$0.contains($1) { $0.append($1) }
        }
        try "#include \"abi.h\"\n\(others.map { "#include <\($0)>\n" }.joined())"
            .write(toFile: constants, atomically: true, encoding: .utf8)
        let preprocessed = try run(["-E", "-dD", constants], flags.ours)
        let macros = MacroDump(parsing: preprocessed).macros
        for family in module.families where !macros.contains(where: { belongs($0, to: family) }) {
            throw Failure(message: "\(isa): \(family.header) defines nothing that starts with \(family.prefix)")
        }
        let wanted = macros.map { ($0, $0.name) }.filter { macro, _ in
            MacroDump.isIoctl(macro) || isError(macro, module.errnoHeader)
                || (module.families + module.numbers).contains { belongs(macro, to: $0) }
        }.map(\.1)
        let values = try evaluate(wanted.map { ($0, $0) }, work) { try run($0, flags.ours) }

        // Clang names a structure "struct x" even when only a typedef calls it x.
        // Some structures are the compiler's own, and named nowhere in the headers.
        var tagged: Set<String> = []
        var named: Set<Substring> = []
        var previous: Substring = ""
        for word in preprocessed.split(whereSeparator: { !($0 == "_" || $0.isLetter || $0.isNumber) }) {
            if previous == "struct" || previous == "union" { tagged.insert("\(previous) \(word)") }
            named.insert(word)
            previous = word
        }
        var layouts = RecordLayouts(parsing: try run(
            ["-fsyntax-only", "-Xclang", "-fdump-record-layouts-complete", umbrella], flags.freebsd))
        layouts.records.removeAll { !named.contains($0.name.split(separator: " ").last!) || $0.name.contains("__va_list") }
        for index in layouts.records.indices where !tagged.contains(layouts.records[index].name) {
            layouts.records[index].name = String(layouts.records[index].name.split(separator: " ").last!)
        }
        var questions: [(name: String, text: String)] = []
        for (index, record) in layouts.records.enumerated() {
            questions.append(("size\(index)", "sizeof(\(record.name))"))
            questions.append(("alignment\(index)", "alignof(\(record.name))"))
            for (number, field) in record.fields.enumerated() {
                questions.append(("field\(index)_\(number)", "__builtin_offsetof(\(record.name), \(field.name))"))
            }
        }
        let answers = try evaluate(questions, work) { try run($0, flags.freebsd) }
        for index in layouts.records.indices {
            layouts.records[index].size = Int(answers["size\(index)"]!)
            layouts.records[index].alignment = Int(answers["alignment\(index)"]!)
            for number in layouts.records[index].fields.indices {
                layouts.records[index].fields[number].offset = Int(answers["field\(index)_\(number)"]!)
            }
        }

        return Facts(headers: headers.sorted(), layouts: layouts, macros: macros, values: values)
    }

    /// Lets the compiler compute expressions, by asking for each as an assembly constant.
    private func evaluate(_ expressions: [(name: String, text: String)], _ work: String,
                          _ run: ([String]) throws -> String) throws -> [String: UInt64] {
        let functions = expressions.map {
            "void value_of_\($0.name)(void) { __asm__ volatile(\"#->\($0.name) %c0\" :: \"i\"((unsigned long)(\($0.text)))); }"
        }
        try "#include \"constants.h\"\n\(functions.joined(separator: "\n"))\n".write(toFile: "\(work)/values.c", atomically: true, encoding: .utf8)
        var values: [String: UInt64] = [:]
        for line in try run(["-S", "-o", "-", "\(work)/values.c"]).split(separator: "\n") {
            guard let arrow = line.range(of: "->") else { continue }
            let words = line[arrow.upperBound...].split(separator: " ")
            guard words.count == 2, let value = Int64(words[1]).map(UInt64.init(bitPattern:)) ?? UInt64(words[1]) else { continue }
            values[String(words[0])] = value
        }
        let missing = expressions.filter { values[$0.name] == nil }
        if !missing.isEmpty { throw Failure(message: "cannot evaluate \(missing.map(\.text).joined(separator: ", "))") }
        return values
    }

    /// The path of a header in FreeBSD's source.
    private func relative(_ path: String, _ isa: ISA) throws -> String {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        guard resolved.hasPrefix(source + "/") else {
            throw Failure(message: "\(isa): \(path) is not one of FreeBSD's files")
        }
        return String(resolved.dropFirst(source.count + 1))
    }

    /// <machine/...> and <x86/...> have no fixed place in FreeBSD's tree.
    private func link(_ isa: ISA) throws {
        let machine = try FreeBSD(isa).target.machine
        let links = "build/\(isa)/abi-source"
        try? FileManager.default.removeItem(atPath: links)
        try FileManager.default.createDirectory(atPath: links, withIntermediateDirectories: true)
        for (name, place) in [("machine", "sys/\(machine)/include"), ("x86", "sys/x86/include")] {
            try FileManager.default.createSymbolicLink(atPath: "\(links)/\(name)", withDestinationPath: "\(source)/\(place)")
        }
    }

    /// The flags that find FreeBSD's headers, for our target and for FreeBSD's own.
    private func flags(_ isa: ISA) throws -> (ours: [String], freebsd: [String]) {
        let links = "build/\(isa)/abi-source"
        let command = try ProbeRunner.command(for: isa)
        guard let target = command.firstIndex(of: "-target") else { throw Failure(message: "no -target in the Swift command") }
        let own = zip(command, command.dropFirst()).filter { $0.0 == "-Xcc" }.map(\.1)
        let common = ["-std=c23", "-nostdlibinc", "-I", links, "-I", "\(source)/sys", "-I", "\(source)/include"]
        let theirs = switch isa {
        case .amd64: ["-target", "x86_64-unknown-freebsd16.0"]
        case .arm64: ["-target", "aarch64-unknown-freebsd16.0"]
        case .riscv64: ["-target", "riscv64-unknown-freebsd16.0", "-march=rv64gc", "-mabi=lp64d"]
        }
        return (["-target", command[target + 1]] + own + common, theirs + common)
    }
}
