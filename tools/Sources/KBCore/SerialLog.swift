// SPDX-License-Identifier: BSD-2-Clause

/// What a machine wrote to its serial port, made readable: no terminal escapes, no
/// carriage returns, and only the last thing written where the loader's spinner was.
public func readableSerial(_ bytes: some Sequence<UInt8>) -> String {
    var text: [UInt8] = []
    var iterator = bytes.makeIterator()
    while let byte = iterator.next() {
        switch byte {
        case 0x1b:
            // "ESC [ parameters letter". Anything else after ESC is one byte.
            guard iterator.next() == UInt8(ascii: "[") else { continue }
            while let next = iterator.next(), !(0x40...0x7e).contains(next) {}
        case 0x08:
            if let last = text.last, last != 0x0a { text.removeLast() }
        case 0x0d: break
        default: text.append(byte)
        }
    }
    return String(decoding: text, as: UTF8.self)
}
