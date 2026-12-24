// SPDX-License-Identifier: BSD-2-Clause
import Foundation
import KBCore

/// Embedded Swift's names start with "$e".
private func isSwift(_ name: String) -> Bool { name.hasPrefix("$e") || name.hasPrefix("$s") }

/// A panic's report with the backtrace's addresses turned into the kernel's function names,
/// by the tools of the pinned toolchain. When they cannot run, the report as it is.
func symbolise(_ report: PanicReport, kernel: String, isa: ISA) -> String {
    let calls = report.calls
    let command = try? String(contentsOfFile: "build/\(isa)/swift-command.txt", encoding: .utf8)
    guard !calls.isEmpty, let compiler = command?.split(separator: " ").first else { return report.symbolised([]) }
    let tools = URL(fileURLWithPath: String(compiler)).deletingLastPathComponent().path
    guard let found = try? capture("\(tools)/llvm-symbolizer",
                                   ["--obj=\(kernel)"] + calls.map { "0x" + String($0, radix: 16) }),
          found.succeeded else { return report.symbolised([]) }
    let places = SymbolPlace.parse(found.output)
    // Only Swift's names go through swift-demangle: it takes an underscore off others. It
    // writes a line for each name.
    let mangled = places.flatMap { $0.map(\.function) }.filter(isSwift)
    let demangled = (try? capture("\(tools)/swift-demangle", ["--simplified", "--compact"] + mangled))
        .flatMap { $0.succeeded ? $0.output.split(separator: "\n").map(String.init) : nil }
    var next = (demangled?.count == mangled.count ? demangled! : mangled).makeIterator()
    let here = FileManager.default.currentDirectoryPath + "/"
    return report.symbolised(places.map { inlined in
        inlined.map { place in
            let name = isSwift(place.function) ? next.next() ?? place.function : place.function
            guard let location = place.location else { return name }
            return "\(name) at \(location.hasPrefix(here) ? String(location.dropFirst(here.count)) : location)"
        }
    })
}
