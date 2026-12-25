// SPDX-License-Identifier: BSD-2-Clause
#if hasFeature(Embedded)

// Functions in a table (docs/lld/foundation.md, Method tables). Swift stores a function value
// with a context that it counts references to, which the kernel does not have. One that
// captures nothing has an empty context, and these keep its code alone. Swift makes no
// `@convention(thin)` function in generic code, so the code word is taken out of the value.
// On the build machine a closure there has a context, with the types in it: so not there.
//
// The type of the function is in the type of the method, so to call it is safe. `First` is
// what it works on. `Data` and `More` are for whatever else it needs, `Void` for nothing: a
// structure for several, since Swift has no list of parameters that may be `inout`.

/// A function value's code and its context.
private func code<Function>(_ function: Function) -> UInt {
    // Sound: a function value is these two words, and `precondition` sees to the size.
    precondition(MemoryLayout<Function>.size == 2 * MemoryLayout<UInt>.size)
    // Sound: the same.
    let words = unsafe unsafeBitCast(function, to: (UInt, UInt).self)
    precondition(words.1 == 0, "a method that captures")
    return words.0
}

/// A function that reads what it works on.
public struct Method<First: ~Copyable & ~Escapable, Data: ~Copyable & ~Escapable, More: ~Copyable & ~Escapable,
                     Result: ~Copyable, Failure: Error>: BitwiseCopyable, Sendable {
    public typealias Function = (borrowing First, inout Data, inout More, inout Sleepable) throws(Failure) -> Result
    private typealias Thin = @convention(thin) (borrowing First, inout Data, inout More, inout Sleepable) throws(Failure) -> Result
    private struct Thick { let function: Function }
    private let word: UInt

    /// A panic if the function captures anything.
    public init(_ function: @escaping Function) { word = code(Thick(function: function)) }

    public func callAsFunction(
        _ first: borrowing First, _ data: inout Data, _ more: inout More, _ context: inout Sleepable
    ) throws(Failure) -> Result {
        // Sound: `init` took the word from a function of this very type, without a context.
        try unsafe unsafeBitCast(word, to: Thin.self)(first, &data, &more, &context)
    }
}

/// A function that changes what it works on.
public struct ChangingMethod<First: ~Copyable & ~Escapable, Data: ~Copyable & ~Escapable, More: ~Copyable & ~Escapable,
                             Result: ~Copyable, Failure: Error>: BitwiseCopyable, Sendable {
    public typealias Function = (inout First, inout Data, inout More, inout Sleepable) throws(Failure) -> Result
    private typealias Thin = @convention(thin) (inout First, inout Data, inout More, inout Sleepable) throws(Failure) -> Result
    private struct Thick { let function: Function }
    private let word: UInt

    public init(_ function: @escaping Function) { word = code(Thick(function: function)) }

    public func callAsFunction(
        _ first: inout First, _ data: inout Data, _ more: inout More, _ context: inout Sleepable
    ) throws(Failure) -> Result {
        // Sound: as above.
        try unsafe unsafeBitCast(word, to: Thin.self)(&first, &data, &more, &context)
    }
}

/// A function that only looks, and never sleeps.
public struct LookMethod<First: ~Copyable & ~Escapable, Data, Result: ~Copyable, Failure: Error>: BitwiseCopyable, Sendable {
    public typealias Function = (borrowing First, Data) throws(Failure) -> Result
    private typealias Thin = @convention(thin) (borrowing First, Data) throws(Failure) -> Result
    private struct Thick { let function: Function }
    private let word: UInt

    public init(_ function: @escaping Function) { word = code(Thick(function: function)) }

    public func callAsFunction(_ first: borrowing First, _ data: Data) throws(Failure) -> Result {
        // Sound: as above.
        try unsafe unsafeBitCast(word, to: Thin.self)(first, data)
    }
}
#endif
