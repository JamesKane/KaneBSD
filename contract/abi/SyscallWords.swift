// SPDX-License-Identifier: BSD-2-Clause

/// A system call's arguments as the registers held them. No call has more than eight.
public typealias SyscallWords = InlineArray<8, UInt>
