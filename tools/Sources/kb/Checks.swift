// SPDX-License-Identifier: BSD-2-Clause
import Foundation
import KBCore

/// The checks of source files, before anything is compiled (docs/design/01-types.md, Build checks).
enum Checks {
    /// Where the kernel's source is (docs/architecture.md, Source layout). Those that do not
    /// exist yet are looked for all the same.
    static let directories = [
        "foundation", "arch", "machine", "lib", "core", "drivers", "services", "contract", "ckpi", "image",
    ]

    /// `isa` has been configured.
    static func run(_ isa: ISA) throws {
        let root = FileManager.default.currentDirectoryPath + "/"
        guard var modules = KernelModule.parse(try String(contentsOfFile: "build/\(isa)/modules.tsv", encoding: .utf8)), !modules.isEmpty else {
            throw Failure(message: "build/\(isa)/modules.tsv is damaged")
        }
        for index in modules.indices {
            modules[index].sources = modules[index].sources.map {
                let path = URL(fileURLWithPath: $0).standardizedFileURL.path
                return path.hasPrefix(root) ? String(path.dropFirst(root.count)) : path
            }
        }

        var swift: [String: String] = [:]
        var faults: [String] = []
        for directory in directories + ["tests"] {
            guard let paths = FileManager.default.enumerator(atPath: directory) else { continue }
            for case let name as String in paths {
                let path = "\(directory)/\(name)"
                if path.hasPrefix("contract/abi/freebsd/") { continue }  // not ours, and unchanged
                if path.contains("/.build/") { continue }  // an editor's index, which git ignores
                if path.hasSuffix(".swift"), directory != "tests", !path.contains("/Tests/"), !path.hasSuffix("/Package.swift") {
                    swift[path] = try String(contentsOfFile: path, encoding: .utf8)
                } else if [".c", ".h", ".S", ".s"].contains(where: path.hasSuffix) {
                    faults += SourceChecks.faults(inC: try String(contentsOfFile: path, encoding: .utf8), path: path)
                }
            }
        }
        faults = SourceChecks.faults(modules: modules, files: swift, ceilings: try String(contentsOfFile: "unsafe.tsv", encoding: .utf8)) + faults
        if !faults.isEmpty { throw Failure(message: "the source breaks a rule of docs/design/01-types.md:\n  " + faults.joined(separator: "\n  ")) }
        print("source checks: \(swift.count) Swift files in \(modules.count) modules")
    }
}
