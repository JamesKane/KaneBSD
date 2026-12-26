// SPDX-License-Identifier: BSD-2-Clause

/// Memory that is about to leave the kernel, and holds nothing old.
@safe public struct ZeroedBuffer: ~Copyable {
    fileprivate let memory: UnsafeMutableRawBufferPointer

    /// Clears `memory`. Nothing else may use it, and it must stay, until this value and the
    /// record made from it are gone.
    @unsafe public init(clearing memory: UnsafeMutableRawBufferPointer) {
        // Sound: the caller promises that the memory is ours.
        unsafe memory.initializeMemory(as: UInt8.self, repeating: 0)
        unsafe self.memory = memory
    }
}

/// One of FreeBSD's structures, built in place for userland.
///
/// Swift does not clear the padding of a structure it initialises, so a structure from the
/// stack would carry old kernel memory out. Copying out takes the bytes of a record, and
/// never a structure.
public struct Record<T: BitwiseCopyable>: ~Copyable {
    private let buffer: ZeroedBuffer

    /// Nil when the buffer is too small for `T`, or not aligned for it.
    public init?(in buffer: consuming ZeroedBuffer) {
        // Sound: only the address is used.
        guard let base = unsafe buffer.memory.baseAddress,
              unsafe buffer.memory.count >= MemoryLayout<T>.size,
              UInt(bitPattern: base) % UInt(MemoryLayout<T>.alignment) == 0
        else { return nil }
        self.buffer = buffer
    }

    /// Sets fields. Assign each field, and never the whole structure: that may write padding.
    public mutating func fill<E: Error>(_ body: (inout T) throws(E) -> Void) throws(E) {
        // Sound: `init` checked size and alignment, and zero bytes are a valid value of
        // every C structure.
        try unsafe body(&buffer.memory.baseAddress!.assumingMemoryBound(to: T.self).pointee)
    }

    /// Exactly the structure, padding included.
    public var bytes: RawSpan {
        @_lifetime(borrow self) borrowing get {
            // Sound: the span cannot outlive `self`, which holds the buffer.
            let span = unsafe RawSpan(_unsafeStart: UnsafeRawPointer(buffer.memory.baseAddress!), byteCount: MemoryLayout<T>.size)
            return unsafe _overrideLifetime(span, borrowing: self)
        }
    }
}

/// `T` built in `words`, which are cleared first, and lent as its bytes: for who has no
/// memory of its own that it may lend as above.
public func withRecord<let count: Int, T: BitwiseCopyable, E: Error>(
    _: T.Type, in words: inout InlineArray<count, UInt64>, fill: (inout T) -> Void,
    lend: (RawSpan) throws(E) -> Void
) throws(E) {
    // Sound: `words` is alive and used by nothing else for as long as the closure runs.
    let isBuilt = withUnsafeMutableBytes(of: &words) { memory in
        // Sound: as above, and the record ends inside the closure.
        guard var record = unsafe Record<T>(in: ZeroedBuffer(clearing: memory)) else { return false }
        record.fill(fill)
        return true
    }
    precondition(isBuilt, "a structure does not fit its words")
    try lend(words.span.bytes.extracting(0..<MemoryLayout<T>.size))
}
