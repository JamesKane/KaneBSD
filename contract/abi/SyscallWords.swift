// SPDX-License-Identifier: BSD-2-Clause

/// A system call's arguments as the registers held them. No call has more than eight.
public typealias SyscallWords = InlineArray<8, UInt>

/// Addresses that a program passed, by what the kernel does there. Nothing has checked them.
public struct UserInput { public let rawValue: UInt; init(truncatingIfNeeded word: UInt) { rawValue = word } }
public struct UserOutput { public let rawValue: UInt; init(truncatingIfNeeded word: UInt) { rawValue = word } }
public struct UserInOut { public let rawValue: UInt; init(truncatingIfNeeded word: UInt) { rawValue = word } }
/// FreeBSD's table does not say what happens at this one.
public struct UserAddress { public let rawValue: UInt; init(truncatingIfNeeded word: UInt) { rawValue = word } }
