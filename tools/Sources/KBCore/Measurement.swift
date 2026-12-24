// SPDX-License-Identifier: BSD-2-Clause

/// What tests/measure/contract.d saw: for each kind of request, its names, and for each
/// name the programs that made it.
public struct Measurement {
    public private(set) var kinds: [String: [String: Set<String>]] = [:]

    /// Reads "kind|name|program" lines. Others are DTrace's own.
    public init(trace: String) {
        for line in trace.split(separator: "\n") {
            // A name can hold the separator. A kind or a program cannot.
            guard let first = line.firstIndex(of: "|"), let last = line.lastIndex(of: "|"), first < last else { continue }
            let kind = String(line[..<first])
            let name = String(line[line.index(after: first)..<last])
            kinds[kind, default: [:]][name, default: []].insert(String(line[line.index(after: last)...]))
        }
    }

    /// One line for each name, in an order that does not change from run to run.
    public func list(_ kind: String) -> String {
        let names = (kinds[kind] ?? [:]).map { name, programs in
            (kind.hasPrefix("ioctl") ? describeIoctl(name) : name, programs)
        }
        return names.sorted { $0.0.utf8.lexicographicallyPrecedes($1.0.utf8) }
            .map { "\($0.0)\t\($0.1.sorted().joined(separator: " "))\n" }.joined()
    }
}

/// An ioctl number in FreeBSD's encoding (sys/ioccom.h), taken apart: group, number,
/// direction and size of its argument.
public func describeIoctl(_ hex: String) -> String {
    guard let command = UInt32(hex.hasPrefix("0x") ? String(hex.dropFirst(2)) : hex, radix: 16) else { return hex }
    let group = UInt8(truncatingIfNeeded: command >> 8)
    let name = (0x21...0x7e).contains(group) ? "'\(Character(Unicode.Scalar(group)))'" : "\(group)"
    let size = (command >> 16) & 0x1fff
    // The kernel reads the argument with IOC_IN, which is _IOW: the program writes it.
    let direction = switch command >> 29 {
    case 0b001: size == 0 ? "_IO" : "_IOWINT"
    case 0b010: "_IOR"
    case 0b100: "_IOW"
    case 0b110: "_IOWR"
    default: "?"
    }
    let digits = String(command, radix: 16)
    return "0x\(String(repeating: "0", count: 8 - digits.count))\(digits) \(direction)(\(name), \(command & 0xff), \(size))"
}
