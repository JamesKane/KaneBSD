// SPDX-License-Identifier: BSD-2-Clause

// How many columns a character of UTF-8 takes, for rubbing it out. Stock asks
// `teken_wcwidth`, whose table is full; this one has the large ranges of Unicode's East
// Asian wide characters and of combining marks, and a character outside them takes one.

private let combining: InlineArray<12, (UInt32, UInt32)> = [
    (0x0300, 0x036f), (0x0483, 0x0489), (0x0591, 0x05bd), (0x0610, 0x061a), (0x064b, 0x065f), (0x1ab0, 0x1aff),
    (0x1dc0, 0x1dff), (0x200b, 0x200f), (0x20d0, 0x20ff), (0xfe00, 0xfe0f), (0xfe20, 0xfe2f), (0xe0100, 0xe01ef),
]

private let wide: InlineArray<14, (UInt32, UInt32)> = [
    (0x1100, 0x115f), (0x2329, 0x232a), (0x2e80, 0x303e), (0x3040, 0x33ff), (0x3400, 0x4dbf), (0x4e00, 0xa4cf),
    (0xac00, 0xd7a3), (0xf900, 0xfaff), (0xfe30, 0xfe6f), (0xff00, 0xff60), (0xffe0, 0xffe6), (0x1f300, 0x1f64f),
    (0x1f900, 0x1f9ff), (0x20000, 0x3fffd),
]

/// 0, 1 or 2, or nil for a control character.
func columns(of codePoint: UInt32) -> Int? {
    if codePoint == 0 { return 0 }
    if codePoint < 32 || (codePoint >= 0x7f && codePoint < 0xa0) { return nil }
    for index in 0..<combining.count where codePoint >= combining[index].0 && codePoint <= combining[index].1 { return 0 }
    for index in 0..<wide.count where codePoint >= wide[index].0 && codePoint <= wide[index].1 { return 2 }
    return 1
}

/// The code point of the `count` bytes, or nil if they are not one character. As stock's,
/// it looks at the number of leading one bits only: so a lone byte that continues a
/// character counts as one byte of it, with what is below the top bit.
func codePoint(_ bytes: InlineArray<4, UInt8>, count: Int) -> UInt32? {
    let lead = bytes[0]
    if (~(lead & 0xf0)).leadingZeroBitCount != count { return nil }
    if count == 1 { return UInt32(lead & 0x7f) }
    var value = UInt32(lead) & (0x7f >> UInt32(count))
    for index in 1..<count { value = value << 6 | UInt32(bytes[index] & 0x3f) }
    return value
}
