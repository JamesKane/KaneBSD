// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// Why a filesystem did not do something.
public enum Refusal: Error, Equatable {
    case errno(Errno)
    /// Nothing was changed, and it is to be asked again: after the layer has let go of all
    /// locks, and then of the write section, and has done `first`.
    case lookAgain(first: Retry?)
}

/// What comes before a second try.
public enum Retry: Equatable, BitwiseCopyable, Sendable {
    /// Wait for memory: the layer's work, which it does while it holds nothing but a file's
    /// range and its offset's flag.
    case memory
    /// `FileSystem.beforeRetry` does it. Only the filesystem knows what the numbers are.
    case work(kind: UInt32, UInt64, UInt64, UInt64, UInt64)
}

/// Runs a foundation call inside a filesystem's function.
public func refusing<R: ~Copyable>(_ body: () throws(Errno) -> R) throws(Refusal) -> R {
    do throws(Errno) { return try body() } catch { throw .errno(error) }
}

/// What becomes of a vnode after its last use.
public enum Fate: Equatable, Sendable {
    /// `needsLastUse` now says no.
    case keep
    /// The file is gone, and its number is free: throw the vnode away.
    case reclaim
}

/// What a name is looked for under the exclusive lock of its directory.
public enum Purpose: Equatable, Sendable { case create, remove, renameFrom, renameTo }

/// Where in a directory a name is, or room for a new one. Two words that only the filesystem
/// understands. It is good for one change, under the hold of the lock that it was found with.
public struct Place: ~Copyable {
    public let first: UInt64
    public let second: UInt64
    #if KANE_DEBUG
    private var directory: UInt = 0
    private var hold: UInt64 = 0
    #endif

    public init(_ first: UInt64, _ second: UInt64 = 0) {
        self.first = first
        self.second = second
    }

    /// The layer notes whose it is, as the filesystem gives it.
    consuming func stamped(directory: UInt, hold: UInt64) -> Place {
        #if KANE_DEBUG
        (self.directory, self.hold) = (directory, hold)
        #endif
        return self
    }

    borrowing func check(directory: UInt, hold: UInt64) {
        #if KANE_DEBUG
        if self.directory != directory { panic("a place in another directory") }
        if self.hold != hold { panic("a place that was found under an earlier hold of the lock") }
        #endif
    }
}

public enum Found: ~Copyable {
    case found(UInt64, Place)
    case absent(Place)
}
