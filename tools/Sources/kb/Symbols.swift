// SPDX-License-Identifier: BSD-2-Clause
import Foundation
import KBCore

/// Embedded Swift's names start with "$e".
private func isSwift(_ name: String) -> Bool { name.hasPrefix("$e") || name.hasPrefix("$s") }

/// The kernel's function names at each address, and where in the source, by the tools of the
/// pinned toolchain. Empty when they cannot run.
func symbolPlaces(_ addresses: [UInt64], kernel: String, isa: ISA) -> [[String]] {
    let command = try? String(contentsOfFile: "build/\(isa)/swift-command.txt", encoding: .utf8)
    guard !addresses.isEmpty, let compiler = command?.split(separator: " ").first else { return [] }
    let tools = URL(fileURLWithPath: String(compiler)).deletingLastPathComponent().path
    guard let found = try? capture("\(tools)/llvm-symbolizer",
                                   ["--obj=\(kernel)"] + addresses.map { "0x" + String($0, radix: 16) }),
          found.succeeded else { return [] }
    let places = SymbolPlace.parse(found.output)
    // Only Swift's names go through swift-demangle: it takes an underscore off others. It
    // writes a line for each name.
    let mangled = places.flatMap { $0.map(\.function) }.filter(isSwift)
    let demangled = (try? capture("\(tools)/swift-demangle", ["--simplified", "--compact"] + mangled))
        .flatMap { $0.succeeded ? $0.output.split(separator: "\n").map(String.init) : nil }
    var next = (demangled?.count == mangled.count ? demangled! : mangled).makeIterator()
    let here = FileManager.default.currentDirectoryPath + "/"
    return places.map { inlined in
        inlined.map { place in
            let name = isSwift(place.function) ? next.next() ?? place.function : place.function
            guard let location = place.location else { return name }
            return "\(name) at \(location.hasPrefix(here) ? String(location.dropFirst(here.count)) : location)"
        }
    }
}

/// A panic's report with the backtrace's addresses turned into names.
func symbolise(_ report: PanicReport, kernel: String, isa: ISA) -> String {
    report.symbolised(symbolPlaces(report.calls, kernel: kernel, isa: isa))
}

/// What `./kb dump` prints of the dump in `file`, which must be of the kernel that is built
/// for its ISA, or for `isa`.
func readDump(_ file: String, isa: ISA? = nil) throws -> String {
    guard let data = FileManager.default.contents(atPath: file) else { throw Failure(message: "cannot read \(file)") }
    let dump: Dump
    do { dump = try Dump(Array(data)) } catch { throw Failure(message: "\(file): \(error.message)") }
    let isa = isa ?? dump.isa
    guard isa == dump.isa else { throw Failure(message: "\(file) is of \(dump.isa), not of \(isa)") }
    let kernel = "build/\(isa)/image/kernel"
    guard let image = FileManager.default.contents(atPath: kernel), let id = buildId(ofElf: Array(image)) else {
        throw Failure(message: "\(kernel) is missing or has no build ID: build it first")
    }
    guard id == dump.buildId else {
        throw Failure(message: "\(file) is not of the kernel in \(kernel): their build IDs differ")
    }
    let addresses = dump.addresses
    let places = symbolPlaces(addresses, kernel: kernel, isa: isa)
    let names = places.count == addresses.count ? Dictionary(uniqueKeysWithValues: zip(addresses, places)) : [:]
    return dump.report(names: names)
}
