// SPDX-License-Identifier: BSD-2-Clause

/// What llvm-nm and llvm-objdump say about one object file.
public struct ObjectListing: Sendable {
    public var symbols: Set<String>
    public var functions: [String: String]

    /// `names` is the output of `llvm-nm --just-symbol-name`. `disassembly` is that of
    /// `llvm-objdump -dr --no-show-raw-insn`.
    public init(names: String, disassembly: String) {
        symbols = Set(names.split(separator: "\n").map(\.trimmed))
        functions = [:]
        var current: String?
        for line in disassembly.split(separator: "\n") {
            if line.hasSuffix(">:"), let open = line.firstIndex(of: "<") {
                let name = String(line[line.index(after: open)...].dropLast(2))
                // A local label is inside a function. RISC-V code has many.
                if name.hasPrefix(".L") { continue }
                current = name
                functions[name] = ""
            } else if let current, let colon = line.firstIndex(of: ":") {
                let words = line[line.index(after: colon)...].split { $0.isWhitespace }
                functions[current]! += words.joined(separator: " ") + "\n"
            }
        }
    }

    /// Why the check fails, or nil when it holds.
    public func failure(of check: Probe.Check) -> String? {
        switch check {
        case .symbol(let name):
            return symbols.contains(name) ? nil : "symbol \(name) is missing"
        case .assembly(let function, let text, let present):
            let code: String
            if function == "*" {
                code = functions.values.joined()
            } else if let found = functions[function] {
                code = found
            } else {
                // Also for a `no-asm`: absence proved on a missing function proves nothing.
                return "there is no function \(function)"
            }
            if code.contains(text) == present { return nil }
            return (present ? "'\(text)' is not in \(function):\n" : "'\(text)' is in \(function):\n") + code
        }
    }
}
