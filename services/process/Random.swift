// SPDX-License-Identifier: BSD-2-Clause
import Core
import KernelFoundation
import Synchronization

// Random words for where a program's parts go and for its canary. A ChaCha20 stream, keyed
// from what the loader got from the firmware and from the counter. It is no more than that:
// the kernel's pool of entropy comes with `getrandom`.

private struct Generator: ~Copyable {
    var key = InlineArray<4, UInt64>(repeating: 0)
    var block: UInt64 = 0
}

private let generator = Late<SpinLock<Generator>>()

/// Makes the generator and mixes `entropy` into its key. At boot, before there is a program.
public func seedRandom(_ entropy: UInt64, _ context: inout Sleepable) throws(Errno) {
    if !generator.isStarted { try generator.start(SpinLock(Generator())) }
    let now = platform.value.now()
    generator.value.withLock(&context) { generator, _ in
        generator.key[0] ^= entropy
        generator.key[1] ^= now
    }
}

/// One word of the stream. Each block's first words become the next key, so that what was
/// given cannot be worked out again from the state.
public func randomWord(_ context: inout Sleepable) -> UInt64 {
    let now = platform.value.now()
    return generator.value.withLock(&context) { generator, _ -> UInt64 in
        generator.block &+= 1
        let out = chaCha20(generator.key, block: generator.block, nonce: now)
        for index in 0..<4 { generator.key[index] = word(out, index) }
        return word(out, 4)
    }
}

/// The word of 64 bits at `index` of a block.
private func word(_ block: InlineArray<16, UInt32>, _ index: Int) -> UInt64 {
    UInt64(block[2 * index]) | UInt64(block[2 * index + 1]) << 32
}

private func rotate(_ value: UInt32, _ by: UInt32) -> UInt32 { value << by | value >> (32 - by) }

private func quarter(_ x: inout InlineArray<16, UInt32>, _ a: Int, _ b: Int, _ c: Int, _ d: Int) {
    x[a] &+= x[b]; x[d] = rotate(x[d] ^ x[a], 16)
    x[c] &+= x[d]; x[b] = rotate(x[b] ^ x[c], 12)
    x[a] &+= x[b]; x[d] = rotate(x[d] ^ x[a], 8)
    x[c] &+= x[d]; x[b] = rotate(x[b] ^ x[c], 7)
}

/// The block function of RFC 8439, with a counter and a nonce of 64 bits each.
private func chaCha20(_ key: InlineArray<4, UInt64>, block: UInt64, nonce: UInt64) -> InlineArray<16, UInt32> {
    var start = InlineArray<16, UInt32>(repeating: 0)
    start[0] = 0x6170_7865
    start[1] = 0x3320_646e
    start[2] = 0x7962_2d32
    start[3] = 0x6b20_6574
    for index in 0..<4 {
        start[4 + 2 * index] = UInt32(truncatingIfNeeded: key[index])
        start[5 + 2 * index] = UInt32(truncatingIfNeeded: key[index] >> 32)
    }
    start[12] = UInt32(truncatingIfNeeded: block)
    start[13] = UInt32(truncatingIfNeeded: block >> 32)
    start[14] = UInt32(truncatingIfNeeded: nonce)
    start[15] = UInt32(truncatingIfNeeded: nonce >> 32)
    var x = start
    for _ in 0..<10 {
        quarter(&x, 0, 4, 8, 12); quarter(&x, 1, 5, 9, 13); quarter(&x, 2, 6, 10, 14); quarter(&x, 3, 7, 11, 15)
        quarter(&x, 0, 5, 10, 15); quarter(&x, 1, 6, 11, 12); quarter(&x, 2, 7, 8, 13); quarter(&x, 3, 4, 9, 14)
    }
    for index in 0..<16 { x[index] &+= start[index] }
    return x
}
