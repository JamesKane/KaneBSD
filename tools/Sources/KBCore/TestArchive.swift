// SPDX-License-Identifier: BSD-2-Clause

/// The archive that the test boots preload as the root filesystem's: `ustar` with `pax`
/// headers, as FreeBSD's `tar` writes it. The order, owners and times are fixed, so that
/// two builds give the same bytes. image/TmpFsTest.swift knows what is in it.
public enum TestArchive {
    private static let time = 1_700_000_000

    public static func bytes() -> [UInt8] {
        var out: [UInt8] = []
        add(&out, "./", "5", mode: 0o755)
        add(&out, "etc/", "5", mode: 0o755)
        add(&out, "etc/motd", mode: 0o644, data: Array("KaneBSD test root.\n".utf8))
        add(&out, "etc/empty", mode: 0o600)
        // The later of two entries of a name is the one that stays.
        add(&out, "etc/dup", mode: 0o600, data: Array("the first one\n".utf8))
        add(&out, "etc/dup", mode: 0o644, data: Array("second\n".utf8))
        add(&out, "bin/", "5", mode: 0o755)
        add(&out, "bin/sh", mode: 0o555, data: (0..<10000).map { UInt8($0 % 251) })
        add(&out, "bin/[", "1", mode: 0o555, link: "bin/sh")
        add(&out, "bin/link", "2", mode: 0o755, link: "sh")
        add(&out, "dev/", "5", mode: 0o755)
        add(&out, "dev/null", "3", mode: 0o666, major: 1, minor: 3)
        add(&out, "var/", "5", mode: 0o755)
        add(&out, "var/run/", "5", mode: 0o755)
        add(&out, "var/run/fifo", "6", mode: 0o600)
        add(&out, "tmp/", "5", mode: 0o1777)
        add(&out, "home/", "5", mode: 0o755)
        add(&out, "home/user/", "5", mode: 0o750, user: 1001)
        add(&out, "home/user/su", mode: 0o4755, user: 1001, data: Array("su\n".utf8))
        // Its directory has no entry.
        add(&out, "implicit/child", mode: 0o644, data: Array("child\n".utf8))
        add(&out, "long/", "5", mode: 0o755)
        // Too long for `ustar`'s two name fields, so an extended header carries it.
        let long = "long/" + String(repeating: "n", count: 200)
        add(&out, "PaxHeader", "x", mode: 0o644, data: record("path", long))
        add(&out, String(long.prefix(99)), mode: 0o644)
        out += [UInt8](repeating: 0, count: 1024)
        return out
    }

    /// `length key=value\n`, whose length counts itself.
    private static func record(_ key: String, _ value: String) -> [UInt8] {
        let rest = " \(key)=\(value)\n"
        var length = rest.utf8.count
        while length != rest.utf8.count + String(length).count { length = rest.utf8.count + String(length).count }
        return Array("\(length)\(rest)".utf8)
    }

    private static func add(
        _ out: inout [UInt8], _ name: String, _ type: Character = "0", mode: Int, user: Int = 0,
        link: String = "", major: Int = 0, minor: Int = 0, data: [UInt8] = []
    ) {
        var header = [UInt8](repeating: 0, count: 512)
        func put(_ text: String, at offset: Int) {
            for (index, byte) in text.utf8.enumerated() { header[offset + index] = byte }
        }
        func number(_ value: Int, at offset: Int, width: Int) {
            let digits = String(value, radix: 8)
            put(String(repeating: "0", count: width - 1 - digits.count) + digits, at: offset)
        }
        put(name, at: 0)
        number(mode, at: 100, width: 8)
        number(user, at: 108, width: 8)
        number(user, at: 116, width: 8)
        number(data.count, at: 124, width: 12)
        number(time, at: 136, width: 12)
        put("        ", at: 148)
        put(String(type), at: 156)
        put(link, at: 157)
        put("ustar", at: 257)
        put("00", at: 263)
        number(major, at: 329, width: 8)
        number(minor, at: 337, width: 8)
        number(header.reduce(0) { $0 + Int($1) }, at: 148, width: 7)
        out += header
        out += data
        out += [UInt8](repeating: 0, count: (512 - data.count % 512) % 512)
    }
}
