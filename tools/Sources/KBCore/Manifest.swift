// SPDX-License-Identifier: BSD-2-Clause

/// The list of files that `makefs` builds a filesystem from, in mtree(5) form, made from
/// the METALOG that FreeBSD's installation writes. The list, and not the files on this
/// machine, says who owns each file.
///
/// An installation runs in parallel and installs some things twice, so its list has no
/// fixed order and repeats itself. Here each path has one entry, the last, and a directory
/// comes before what is in it.
public struct Manifest {
    private var entries: [Substring: Substring] = [:]

    public init(metalog: String) {
        for line in metalog.split(separator: "\n") where !line.hasPrefix("#") { add(line) }
    }

    /// Puts the file `source` of this machine at `path` (which starts with "./"), in place
    /// of what is there.
    public mutating func place(_ source: String, at path: String, mode: String) {
        add("\(path) type=file uname=root gname=wheel mode=\(mode) contents=\(source)")
    }

    public mutating func addDirectory(_ path: String) {
        add("\(path) type=dir uname=root gname=wheel mode=0755")
    }

    private mutating func add(_ entry: Substring) {
        entries[entry.prefix { $0 != " " }] = entry
    }

    private mutating func add(_ entry: String) { add(entry[...]) }

    public var text: String {
        let sorted = entries.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }
        return "#mtree 2.0\n" + sorted.map { $0.value + "\n" }.joined()
    }
}
