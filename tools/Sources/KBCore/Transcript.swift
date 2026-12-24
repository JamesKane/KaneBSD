// SPDX-License-Identifier: BSD-2-Clause

/// What a test script wrote, cut out of a machine's console, and its exit status.
public struct Transcript: Equatable, Sendable {
    public static let begin = "KB: begin"
    public static let end = "KB: end "

    public var lines: [String]
    public var status: Int

    public init(lines: [String], status: Int) {
        self.lines = lines
        self.status = status
    }

    /// Nil until the console holds the whole of it.
    public init?(console: String) {
        let all = console.split(separator: "\n", omittingEmptySubsequences: false)
        guard let first = all.firstIndex(of: Self.begin[...]) else { return nil }
        // Without the last piece: its line may still be arriving.
        let rest = all[(first + 1)...].dropLast()
        // A program that ends in the middle of a line has the marker right after its text.
        for (index, line) in zip(rest.indices, rest) {
            guard let marker = line.lastRange(of: Self.end), let status = Int(line[marker.upperBound...]) else { continue }
            lines = rest[..<index].map(String.init)
            if marker.lowerBound > line.startIndex { lines.append(String(line[..<marker.lowerBound])) }
            self.status = status
            return
        }
        return nil
    }

    /// Nil when both are the same. Otherwise the first place where they are not.
    public func difference(from expected: Transcript) -> String? {
        for index in 0..<max(lines.count, expected.lines.count) {
            let ours = index < lines.count ? lines[index] : nil
            let theirs = index < expected.lines.count ? expected.lines[index] : nil
            if ours != theirs {
                return "line \(index + 1)\n  stock:   \(theirs ?? "(ended)")\n  KaneBSD: \(ours ?? "(ended)")"
            }
        }
        return status == expected.status ? nil : "exit status: stock \(expected.status), KaneBSD \(status)"
    }
}

extension Substring {
    fileprivate func lastRange(of text: String) -> Range<Index>? {
        var found: Range<Index>?
        for start in indices where self[start...].hasPrefix(text) {
            found = start..<index(start, offsetBy: text.count)
        }
        return found
    }
}

/// Text after which a FreeBSD kernel or our own will not finish a script.
public func reasonItStopped(console: String) -> String? {
    let signs = [
        ("\npanic: ", "it panicked"), ("\ndb> ", "it is in the kernel debugger"),
        ("\nmountroot> ", "it found no root"), ("Enter full pathname of shell", "init could not run the script"),
        ("\nKaneBSD: halted", "it halted"), ("\nOK ", "the loader could not start the kernel"),
    ]
    return signs.first { console.contains($0.0) }?.1
}
