// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

// A reader of `ustar` archives, with what FreeBSD's `tar` adds to them: pax extended
// headers for what does not fit, and numbers in base 256. It takes no memory and trusts
// nothing: every defect is an `ArchiveError`, nothing outside the archive is read, and each
// step goes forward.

/// What is wrong with an archive.
public enum ArchiveError: Error, Equatable, Sendable {
    /// It ends inside an entry, or without its end mark.
    case truncated
    case checksum
    /// Not a header of `ustar`.
    case magic
    case number
    /// A name that is empty, has a zero byte or a `..`, or is longer than there is room for.
    case name
    case extendedHeader
    /// A kind of entry that is not read, by its type byte.
    case type(UInt8)
    /// A file that is stored with its holes left out.
    case sparse
}

public enum EntryKind: Equatable, Sendable {
    case file, hardLink, symbolicLink, characterDevice, blockDevice, directory, fifo
}

public struct ArchiveTime: Equatable, BitwiseCopyable, Sendable {
    public var seconds: Int64
    public var nanoseconds: UInt32
    public init(seconds: Int64 = 0, nanoseconds: UInt32 = 0) {
        self.seconds = seconds
        self.nanoseconds = nanoseconds
    }
}

private var blockSize: Int { 512 }

/// One file of the archive. It borrows the archive: names and data are not copied.
public struct ArchiveEntry: ~Copyable, ~Escapable {
    public let kind: EntryKind
    /// The permission bits, and the set-ID and sticky bits.
    public let mode: UInt16
    public let user: UInt32
    public let group: UInt32
    public let modified: ArchiveTime
    /// As `modified` where the archive does not say.
    public let accessed: ArchiveTime
    /// Of a device.
    public let major: UInt32
    public let minor: UInt32

    private let archive: RawSpan
    /// Empty for none. The name follows it, after a slash.
    private let prefix: Range<Int>
    private let name: Range<Int>
    private let link: Range<Int>
    private let contents: Range<Int>

    @_lifetime(copy archive)
    fileprivate init(_ archive: RawSpan, _ fields: Fields) {
        self.archive = archive
        kind = fields.kind
        mode = fields.mode
        user = fields.user
        group = fields.group
        modified = fields.modified
        accessed = fields.accessed
        major = fields.major
        minor = fields.minor
        prefix = fields.prefix
        name = fields.name
        link = fields.link
        contents = fields.contents
    }

    /// A file's bytes.
    public var data: RawSpan {
        @_lifetime(copy self) get { archive.extracting(contents) }
    }

    /// The text of a symbolic link, or the name that a hard link goes to, as it is stored.
    public var linkText: RawSpan {
        @_lifetime(copy self) get { archive.extracting(link) }
    }

    /// The name, as components with one slash between them: without a leading `/` or `./`,
    /// and without a slash at the end. Returns how many bytes; 0 is the archive's top.
    public func path(into buffer: inout MutableRawSpan) throws(ArchiveError) -> Int {
        var count = 0
        try addComponents(of: archive.extracting(prefix), into: &buffer, &count)
        try addComponents(of: archive.extracting(name), into: &buffer, &count)
        return count
    }

    /// The same for the name that a hard link goes to.
    public func linkPath(into buffer: inout MutableRawSpan) throws(ArchiveError) -> Int {
        var count = 0
        try addComponents(of: archive.extracting(link), into: &buffer, &count)
        if count == 0 { throw .name }
        return count
    }
}

/// What an extended header said, or what the header says. `??` loses the error's type.
private func or<T>(_ given: T?, _ read: () throws(ArchiveError) -> T) throws(ArchiveError) -> T {
    if let given { return given }
    return try read()
}

private func addComponents(of text: RawSpan, into buffer: inout MutableRawSpan, _ count: inout Int) throws(ArchiveError) {
    var at = 0
    while at < text.byteCount {
        var end = at
        while end < text.byteCount && byte(text, end) != 0x2f {
            if byte(text, end) == 0 { throw .name }
            end += 1
        }
        let length = end - at
        let isDot = length == 1 && byte(text, at) == 0x2e
        // It could name a file that is outside of where the archive is unpacked.
        if length == 2 && byte(text, at) == 0x2e && byte(text, at + 1) == 0x2e { throw .name }
        if length > 0 && !isDot {
            if count + length + (count > 0 ? 1 : 0) > buffer.byteCount { throw .name }
            if count > 0 {
                buffer.storeBytes(of: 0x2f, toByteOffset: count, as: UInt8.self)
                count += 1
            }
            for index in at..<end {
                buffer.storeBytes(of: byte(text, index), toByteOffset: count, as: UInt8.self)
                count += 1
            }
        }
        at = end + 1
    }
}

private func byte(_ bytes: RawSpan, _ at: Int) -> UInt8 { bytes.load(fromByteOffset: at, as: UInt8.self) }

/// What a header and what came before it say of one entry. Places are in the archive.
private struct Fields {
    var kind = EntryKind.file
    var mode: UInt16 = 0
    var user: UInt32 = 0
    var group: UInt32 = 0
    var modified = ArchiveTime()
    var accessed = ArchiveTime()
    var major: UInt32 = 0
    var minor: UInt32 = 0
    var prefix = 0..<0
    var name = 0..<0
    var link = 0..<0
    var contents = 0..<0
}

/// What extended headers say in place of the next header's fields. Nil: nothing.
private struct Overrides {
    var path: Range<Int>?
    var linkPath: Range<Int>?
    var size: UInt64?
    var user: UInt32?
    var group: UInt32?
    var modified: ArchiveTime?
    var accessed: ArchiveTime?
    var major: UInt32?
    var minor: UInt32?
}

/// Goes through an archive from its start.
public struct ArchiveReader: ~Copyable, ~Escapable {
    private let archive: RawSpan
    private var offset = 0
    private var isOver = false

    @_lifetime(copy archive)
    public init(_ archive: RawSpan) { self.archive = archive }

    /// The next entry, or nil after the last. After an error the reader is not to be used
    /// again, and says nil.
    @_lifetime(copy self)
    public mutating func next() throws(ArchiveError) -> ArchiveEntry? {
        if isOver { return nil }
        do throws(ArchiveError) {
            guard let fields = try read() else {
                isOver = true
                return nil
            }
            return ArchiveEntry(archive, fields)
        } catch {
            isOver = true
            throw error
        }
    }

    private mutating func read() throws(ArchiveError) -> Fields? {
        var overrides = Overrides()
        var isExtended = false
        while true {
            if archive.byteCount - offset < blockSize { throw .truncated }
            let header = offset
            if isZero(header) {
                // An extended header is of an entry that must come.
                if isExtended { throw .extendedHeader }
                return nil
            }
            try checkSum(header)
            let isPosix = matches(header + 257, "ustar\u{0}00")
            if !isPosix && !matches(header + 257, "ustar  \u{0}") { throw .magic }
            let type = byte(archive, header + 156)
            offset += blockSize
            switch type {
            case UInt8(ascii: "x"):
                try extended(try take(try unsigned(header + 124, 12)), &overrides)
                isExtended = true
            case UInt8(ascii: "g"):
                // What holds for all entries, which we have no use for.
                _ = try take(try unsigned(header + 124, 12))
            default:
                return try entry(header, type, isPosix, overrides)
            }
        }
    }

    /// The data of `size` bytes that is next, which is then passed.
    private mutating func take(_ size: UInt64) throws(ArchiveError) -> Range<Int> {
        if offset > archive.byteCount || size > UInt64(archive.byteCount - offset) { throw .truncated }
        let range = offset..<offset + Int(size)
        offset += (Int(size) + blockSize - 1) & ~(blockSize - 1)
        return range
    }

    private mutating func entry(_ header: Int, _ type: UInt8, _ isPosix: Bool, _ overrides: Overrides)
        throws(ArchiveError) -> Fields {
        var fields = Fields()
        fields.name = overrides.path ?? text(header, 100)
        // The older GNU header has other things where the prefix is.
        if isPosix && overrides.path == nil { fields.prefix = text(header + 345, 155) }
        fields.link = overrides.linkPath ?? text(header + 157, 100)
        fields.mode = UInt16(truncatingIfNeeded: try unsigned(header + 100, 8) & 0o7777)
        fields.user = try or(overrides.user) { () throws(ArchiveError) in try word(header + 108, 8) }
        fields.group = try or(overrides.group) { () throws(ArchiveError) in try word(header + 116, 8) }
        fields.modified = try or(overrides.modified) { () throws(ArchiveError) in
            ArchiveTime(seconds: try number(header + 136, 12))
        }
        fields.accessed = overrides.accessed ?? fields.modified
        var size = try or(overrides.size) { () throws(ArchiveError) in try unsigned(header + 124, 12) }
        var isDevice = false
        switch type {
        case 0, UInt8(ascii: "0"), UInt8(ascii: "7"):
            // Before `ustar`, a directory was a file whose name ends in a slash.
            let isDirectory = type == 0 && !fields.name.isEmpty && byte(archive, fields.name.upperBound - 1) == 0x2f
            fields.kind = isDirectory ? .directory : .file
        case UInt8(ascii: "1"): fields.kind = .hardLink
        case UInt8(ascii: "2"): fields.kind = .symbolicLink
        case UInt8(ascii: "3"): (fields.kind, isDevice) = (.characterDevice, true)
        case UInt8(ascii: "4"): (fields.kind, isDevice) = (.blockDevice, true)
        case UInt8(ascii: "5"): fields.kind = .directory
        case UInt8(ascii: "6"): fields.kind = .fifo
        default: throw .type(type)
        }
        if isDevice {
            fields.major = try or(overrides.major) { () throws(ArchiveError) in try word(header + 329, 8) }
            fields.minor = try or(overrides.minor) { () throws(ArchiveError) in try word(header + 337, 8) }
        }
        // Only a file has data. A hard link may have the file's again, which is passed over.
        if fields.kind != .file && fields.kind != .hardLink { size = 0 }
        let data = try take(size)
        if fields.kind == .file { fields.contents = data }
        return fields
    }

    private func isZero(_ block: Int) -> Bool {
        for index in block..<block + blockSize where byte(archive, index) != 0 { return false }
        return true
    }

    private func matches(_ at: Int, _ expected: StaticString) -> Bool {
        let bytes = expected.bytes
        for index in 0..<bytes.byteCount where byte(archive, at + index) != byte(bytes, index) { return false }
        return true
    }

    /// The sum of the header's bytes, with those of the sum itself taken as spaces.
    private func checkSum(_ header: Int) throws(ArchiveError) {
        var sum: UInt64 = 8 * 0x20
        for index in 0..<blockSize where index < 148 || index >= 156 { sum += UInt64(byte(archive, header + index)) }
        if try unsigned(header + 148, 8) != sum { throw .checksum }
    }

    /// A field that holds text: up to its zero byte, or all of it.
    private func text(_ at: Int, _ length: Int) -> Range<Int> {
        var end = at
        while end < at + length && byte(archive, end) != 0 { end += 1 }
        return at..<end
    }

    /// Octal digits, with spaces before them and spaces or zero bytes after, or a number in
    /// base 256, which the first bit says.
    private func number(_ at: Int, _ length: Int) throws(ArchiveError) -> Int64 {
        let first = byte(archive, at)
        if first & 0x80 != 0 {
            // The second bit is the sign.
            var value = Int64(first & 0x7f)
            if first & 0x40 != 0 { value |= ~0x7f }
            for index in at + 1..<at + length {
                if value > Int64.max >> 8 || value < Int64.min >> 8 { throw .number }
                value = value << 8 | Int64(byte(archive, index))
            }
            return value
        }
        var index = at
        let end = at + length
        while index < end && byte(archive, index) == 0x20 { index += 1 }
        var value: Int64 = 0
        while index < end {
            let digit = byte(archive, index) &- 0x30
            if digit > 7 { break }
            if value > Int64.max >> 3 { throw .number }
            value = value << 3 | Int64(digit)
            index += 1
        }
        while index < end {
            let rest = byte(archive, index)
            if rest != 0x20 && rest != 0 { throw .number }
            index += 1
        }
        return value
    }

    private func unsigned(_ at: Int, _ length: Int) throws(ArchiveError) -> UInt64 {
        let value = try number(at, length)
        if value < 0 { throw .number }
        return UInt64(value)
    }

    private func word(_ at: Int, _ length: Int) throws(ArchiveError) -> UInt32 {
        let value = try unsigned(at, length)
        if value > UInt64(UInt32.max) { throw .number }
        return UInt32(value)
    }

    // MARK: Extended headers

    /// Records of the form `length key=value`, each with a newline at its end. The length
    /// counts the whole record.
    private func extended(_ records: Range<Int>, _ overrides: inout Overrides) throws(ArchiveError) {
        var at = records.lowerBound
        while at < records.upperBound {
            var index = at
            var length = 0
            while index < records.upperBound && byte(archive, index) &- 0x30 <= 9 {
                length = length * 10 + Int(byte(archive, index) - 0x30)
                if length > records.upperBound - at { throw .extendedHeader }
                index += 1
            }
            let end = at + length
            // Digits, a space, a key of at least one byte, `=` and the newline.
            if index == at || index >= end || byte(archive, index) != 0x20 || byte(archive, end - 1) != 0x0a {
                throw .extendedHeader
            }
            let key = index + 1
            var equals = key
            while equals < end - 1 && byte(archive, equals) != 0x3d { equals += 1 }
            if equals == key || equals >= end - 1 { throw .extendedHeader }
            try apply(key..<equals, equals + 1..<end - 1, &overrides)
            at = end
        }
    }

    private func apply(_ key: Range<Int>, _ value: Range<Int>, _ overrides: inout Overrides) throws(ArchiveError) {
        func isKey(_ name: StaticString) -> Bool { key.count == name.utf8CodeUnitCount && matches(key.lowerBound, name) }
        // An empty value takes an earlier record's back.
        let isEmpty = value.isEmpty
        if isKey("path") {
            overrides.path = isEmpty ? nil : value
        } else if isKey("linkpath") {
            overrides.linkPath = isEmpty ? nil : value
        } else if isKey("size") {
            overrides.size = isEmpty ? nil : try decimal(value)
        } else if isKey("uid") {
            overrides.user = isEmpty ? nil : try decimalWord(value)
        } else if isKey("gid") {
            overrides.group = isEmpty ? nil : try decimalWord(value)
        } else if isKey("mtime") {
            overrides.modified = isEmpty ? nil : try time(value)
        } else if isKey("atime") {
            overrides.accessed = isEmpty ? nil : try time(value)
        } else if isKey("SCHILY.devmajor") {
            overrides.major = isEmpty ? nil : try decimalWord(value)
        } else if isKey("SCHILY.devminor") {
            overrides.minor = isEmpty ? nil : try decimalWord(value)
        } else if key.count > 11 && matches(key.lowerBound, "GNU.sparse.") {
            throw .sparse
        }
    }

    private func decimal(_ digits: Range<Int>) throws(ArchiveError) -> UInt64 {
        if digits.isEmpty { throw .number }
        var value: UInt64 = 0
        for index in digits {
            let digit = byte(archive, index) &- 0x30
            if digit > 9 { throw .number }
            let (product, first) = value.multipliedReportingOverflow(by: 10)
            let (sum, second) = product.addingReportingOverflow(UInt64(digit))
            if first || second { throw .number }
            value = sum
        }
        return value
    }

    private func decimalWord(_ digits: Range<Int>) throws(ArchiveError) -> UInt32 {
        let value = try decimal(digits)
        if value > UInt64(UInt32.max) { throw .number }
        return UInt32(value)
    }

    /// Seconds, which may be negative, and perhaps a point and a fraction.
    private func time(_ text: Range<Int>) throws(ArchiveError) -> ArchiveTime {
        let isNegative = byte(archive, text.lowerBound) == UInt8(ascii: "-")
        let start = text.lowerBound + (isNegative ? 1 : 0)
        var point = start
        while point < text.upperBound && byte(archive, point) != UInt8(ascii: ".") { point += 1 }
        let whole = try decimal(start..<point)
        if whole > UInt64(Int64.max) { throw .number }
        var nanoseconds: UInt32 = 0
        var unit: UInt32 = 100_000_000
        if point < text.upperBound {
            for index in point + 1..<text.upperBound {
                let digit = byte(archive, index) &- 0x30
                if digit > 9 { throw .number }
                nanoseconds += UInt32(digit) * unit
                unit /= 10
            }
        }
        var seconds = isNegative ? -Int64(whole) : Int64(whole)
        // The nanoseconds count forward from the seconds.
        if isNegative && nanoseconds != 0 {
            seconds -= 1
            nanoseconds = 1_000_000_000 - nanoseconds
        }
        return ArchiveTime(seconds: seconds, nanoseconds: nanoseconds)
    }
}
