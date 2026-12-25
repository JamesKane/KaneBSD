// SPDX-License-Identifier: BSD-2-Clause

/// A set of signals, with the layout of stock's `sigset_t`: signal 1 is the lowest bit.
public struct SignalSet: Equatable, BitwiseCopyable, Sendable {
    /// Signals 1 to 64, and 65 to 128.
    public var low, high: UInt64

    public init(low: UInt64 = 0, high: UInt64 = 0) {
        self.low = low
        self.high = high
    }
    public init(_ signal: Signal) {
        self.init()
        insert(signal)
    }

    public static var none: SignalSet { SignalSet() }
    public static var all: SignalSet { SignalSet(low: .max, high: .max) }
    /// `SIGKILL` and `SIGSTOP`, which are in no mask.
    public static var neverBlocked: SignalSet { SignalSet(.kill) | SignalSet(.stop) }

    public var isEmpty: Bool { low | high == 0 }
    /// The one with the lowest number.
    public var first: Signal? {
        if low != 0 { return Signal(Int32(low.trailingZeroBitCount) + 1) }
        if high != 0 { return Signal(Int32(high.trailingZeroBitCount) + 65) }
        return nil
    }

    public func contains(_ signal: Signal) -> Bool {
        let bit = signal.rawValue - 1
        return (bit < 64 ? low : high) >> UInt64(bit & 63) & 1 != 0
    }
    public mutating func insert(_ signal: Signal) {
        let bit = signal.rawValue - 1
        if bit < 64 { low |= 1 << UInt64(bit) } else { high |= 1 << UInt64(bit - 64) }
    }
    public mutating func remove(_ signal: Signal) { self = subtracting(SignalSet(signal)) }

    public static func | (left: SignalSet, right: SignalSet) -> SignalSet {
        SignalSet(low: left.low | right.low, high: left.high | right.high)
    }
    public static func & (left: SignalSet, right: SignalSet) -> SignalSet {
        SignalSet(low: left.low & right.low, high: left.high & right.high)
    }
    public func subtracting(_ other: SignalSet) -> SignalSet {
        SignalSet(low: low & ~other.low, high: high & ~other.high)
    }

    /// This set as a thread's mask, or as the mask of an action.
    public var asMask: SignalSet { subtracting(.neverBlocked) }
}
