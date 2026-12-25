// SPDX-License-Identifier: BSD-2-Clause

/// One Swift module of the kernel, as CMake declares it (cmake/KaneModule.cmake).
public struct KernelModule: Equatable, Sendable {
    public var name: String
    public var layer: Int
    /// Swift and C modules that it may import.
    public var imports: Set<String>
    public var sources: [String]

    public static func parse(_ table: String) -> [KernelModule]? {
        var modules: [KernelModule] = []
        for line in table.split(separator: "\n") {
            let columns = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard columns.count == 5, let layer = Int(columns[1]) else { return nil }
            func words(_ column: Substring) -> [String] { column.split(separator: " ").map(String.init) }
            modules.append(KernelModule(name: String(columns[0]), layer: layer,
                                        imports: Set(words(columns[2]) + words(columns[3])), sources: words(columns[4])))
        }
        return modules
    }

    /// Whether the module may hold unsafe code. The architecture allows it in the foundation,
    /// L1 and L3, and in the image, which joins the layers. Above that there is one exception.
    public var allowsUnsafe: Bool {
        [0, 1, 3, 7].contains(layer) || name == "ABI"
    }
}

/// What can be seen in one Swift file without compiling it.
public struct SwiftSource {
    private let lines: [Substring]
    /// The same lines without comments and without the text of strings.
    private let code: [Substring]

    public init(_ text: String) {
        lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        code = Substring(Self.codeOnly(text)).split(separator: "\n", omittingEmptySubsequences: false)
    }

    /// Lines that hold unsafe code, or that tell the compiler to trust them.
    public var unsafeLines: [Int] {
        code.indices.filter { index in
            Self.words(code[index]).contains { Self.trusting.contains($0) || $0.hasPrefix("_unsafe") }
        }.map { $0 + 1 }
    }

    /// Of these, the lines with an `unsafe` expression that nothing says is sound: no comment
    /// with "Sound:" is above it in the same declaration.
    public var unexplained: [Int] {
        code.indices.filter { index in
            guard Self.hasUnsafeExpression(code[index]) else { return false }
            if lines[index].contains("Sound:") { return false }
            var indent = Self.indent(lines[index])
            var above = index
            // A one-line declaration has its comment above it.
            var isInside = !Self.isDeclaration(code[index])
            while above > 0 {
                above -= 1
                let line = lines[above].drop { $0 == " " }
                if line.isEmpty { return true }
                if line.hasPrefix("//") {
                    if line.contains("Sound:") { return false }
                    continue
                }
                if !isInside { return true }
                if Self.indent(lines[above]) < indent {
                    indent = Self.indent(lines[above])
                    if Self.isDeclaration(code[above]) { isInside = false }
                }
            }
            return true
        }.map { $0 + 1 }
    }

    public var imports: [(line: Int, module: String)] {
        code.indices.compactMap { index in
            let words = Self.words(code[index])
            guard let place = words.firstIndex(of: "import"), place + 1 < words.count, place < 3 else { return nil }
            let kinds: Set<Substring> = ["struct", "class", "enum", "protocol", "func", "var", "let", "typealias"]
            let name = kinds.contains(words[place + 1]) && place + 2 < words.count ? words[place + 2] : words[place + 1]
            return (index + 1, String(name))
        }
    }

    /// Uses of `OptionSet`, of the atomic operations that check for overflow in a loop, and of
    /// an accessor that Swift 6.4.4 compiles wrongly.
    public var refused: [(line: Int, reason: String)] {
        code.indices.compactMap { index in
            if Self.words(code[index]).contains("OptionSet") {
                return (index + 1, "OptionSet can allocate. Use BitFlags")
            }
            if Set(["nonmutating", "mutate"]).isSubset(of: Self.words(code[index])) {
                return (index + 1, "a change through a nonmutating mutate destroys the value. Use unsafeAddress and unsafeMutableAddress")
            }
            let line = code[index]
            if line.contains("ordering:"), line.contains(".add(") || line.contains(".subtract(") {
                return (index + 1, "a checked atomic is a loop, and can starve a CPU. Use wrappingAdd or wrappingSubtract")
            }
            return nil
        }
    }

    // MARK: Reading

    private static let trusting: Set<Substring> = ["unsafe", "safe", "unchecked", "unowned"]

    private static func hasUnsafeExpression(_ line: Substring) -> Bool {
        var rest = line
        while let place = rest.firstIndex(of: "u") {
            let word = rest[place...].prefix { $0.isLetter || $0.isNumber || $0 == "_" }
            let before = place == rest.startIndex ? nil : rest[rest.index(before: place)]
            let isWhole = before.map { !($0.isLetter || $0.isNumber || $0 == "_" || $0 == "@" || $0 == "." || $0 == "`") } ?? true
            // nonisolated(unsafe) is a declaration, and no expression.
            if word == "unsafe", isWhole, !(before == "(" && rest[word.endIndex...].hasPrefix(")")) { return true }
            rest = rest[(word.isEmpty ? rest.index(after: place) : word.endIndex)...]
        }
        return false
    }

    private static func isDeclaration(_ line: Substring) -> Bool {
        let declaring: Set<Substring> = ["func", "init", "deinit", "subscript", "struct", "enum", "extension", "protocol", "class"]
        let words = words(line)
        if words.contains(where: declaring.contains) { return true }
        return words.contains("var") && line.hasSuffix("{")
    }

    private static func indent(_ line: Substring) -> Int { line.prefix { $0 == " " }.count }

    private static func words(_ line: Substring) -> [Substring] {
        line.split { !($0.isLetter || $0.isNumber || $0 == "_") }
    }

    /// Replaces comments and the text of strings by nothing, and keeps the line ends and the
    /// code inside `\( )`.
    static func codeOnly(_ text: String) -> String {
        enum Place { case code(parentheses: Int), string(quotes: Int) }
        var result = ""
        var places = [Place.code(parentheses: 0)]
        var rest = Substring(text)
        func startsWith(_ prefix: String) -> Bool { rest.hasPrefix(prefix) }
        while let character = rest.first {
            switch places[places.count - 1] {
            case .code(let parentheses):
                if startsWith("//") {
                    rest = rest.drop { $0 != "\n" }
                } else if startsWith("/*") {
                    var depth = 0
                    repeat {
                        if startsWith("/*") { depth += 1; rest = rest.dropFirst(2) }
                        else if startsWith("*/") { depth -= 1; rest = rest.dropFirst(2) }
                        else { if rest.first == "\n" { result.append("\n") }; rest = rest.dropFirst() }
                    } while depth > 0 && !rest.isEmpty
                } else if character == "\"" {
                    let quotes = startsWith("\"\"\"") ? 3 : 1
                    places.append(.string(quotes: quotes))
                    rest = rest.dropFirst(quotes)
                    result.append("\"")
                } else {
                    result.append(character)
                    rest = rest.dropFirst()
                    if character == "(" { places[places.count - 1] = .code(parentheses: parentheses + 1) }
                    if character == ")" {
                        if parentheses == 0, places.count > 1 { places.removeLast() }
                        else { places[places.count - 1] = .code(parentheses: parentheses - 1) }
                    }
                }
            case .string(let quotes):
                if startsWith("\\(") {
                    places.append(.code(parentheses: 0))
                    rest = rest.dropFirst(2)
                    result.append("(")
                } else if character == "\\" {
                    rest = rest.dropFirst(2)
                } else if startsWith(String(repeating: "\"", count: quotes)) {
                    places.removeLast()
                    rest = rest.dropFirst(quotes)
                    result.append("\"")
                } else {
                    if character == "\n" { result.append("\n") }
                    rest = rest.dropFirst()
                }
            }
        }
        return result
    }
}

/// What the build refuses in the kernel's source files.
public enum SourceChecks {
    /// The faults in the Swift files of the modules, as "path:line: what is wrong".
    /// `ceilings` is the text of unsafe.tsv.
    public static func faults(modules: [KernelModule], files: [String: String], ceilings: String) -> [String] {
        var faults: [String] = []
        var allowed: [Substring: Int] = [:]
        for (index, line) in ceilings.split(separator: "\n").enumerated() where index > 0 {
            let columns = line.split(separator: "\t")
            guard columns.count == 2, let count = Int(columns[1]), count > 0, allowed[columns[0]] == nil else {
                faults.append("unsafe.tsv:\(index + 1): a row is a file and a count above zero, once for each file")
                continue
            }
            allowed[columns[0]] = count
        }

        var owners: [String: KernelModule] = [:]
        for module in modules { for path in module.sources { owners[path] = module } }
        for (path, text) in files.sorted(by: { $0.key < $1.key }) {
            guard let module = owners[path] else {
                faults.append("\(path): belongs to no module, so nothing checks it")
                continue
            }
            let source = SwiftSource(text)
            for (line, name) in source.imports where !module.imports.union(["Synchronization"]).contains(name) {
                faults.append("\(path):\(line): \(module.name) may not import \(name). Its CMakeLists.txt says what it may")
            }
            for (line, reason) in source.refused { faults.append("\(path):\(line): \(reason)") }
            let unsafeLines = source.unsafeLines
            let ceiling = allowed.removeValue(forKey: Substring(path)) ?? 0
            if !module.allowsUnsafe {
                for line in unsafeLines { faults.append("\(path):\(line): unsafe code in L\(module.layer), which has none") }
            } else if unsafeLines.count != ceiling {
                faults.append("\(path): \(unsafeLines.count) lines with unsafe code, and unsafe.tsv says \(ceiling)")
            }
            for line in source.unexplained { faults.append("\(path):\(line): no `Sound:` comment says why this is right") }
        }
        for path in allowed.keys.sorted() { faults.append("unsafe.tsv: there is no \(path)") }
        return faults
    }

    /// The faults in one C or assembly file. It says why it is not Swift, and code is where
    /// the architecture allows it.
    public static func faults(inC text: String, path: String) -> [String] {
        var faults: [String] = []
        let isAssembly = path.hasSuffix(".S") || path.hasSuffix(".s")
        let opening: Substring
        if text.hasPrefix("/*"), let end = text.range(ofFirst: "*/") { opening = text[..<end] } else { opening = "" }
        if !opening.contains(isAssembly ? "Assembly, because" : "C, because") {
            faults.append("\(path):1: the opening comment must say \"\(isAssembly ? "Assembly" : "C"), because ...\": why it is not Swift")
        }
        if !path.hasSuffix(".h"), !["arch/", "ckpi/", "tests/", "contract/abi/generated/"].contains(where: path.hasPrefix) {
            faults.append("\(path): C and assembly code belong in arch/")
        }
        return faults
    }
}

private extension String {
    func range(ofFirst text: String) -> Index? {
        var rest = self[...]
        while !rest.isEmpty {
            if rest.hasPrefix(text) { return rest.startIndex }
            rest = rest.dropFirst()
        }
        return nil
    }
}
