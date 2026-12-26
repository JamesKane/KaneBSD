// SPDX-License-Identifier: BSD-2-Clause
import ABI
import KernelFoundation

public struct Execve: CallDecoding {
    public let path: UserInput
    public let arguments: UserInput
    public let environment: UserInput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        path = UserInput(truncatingIfNeeded: words[0])
        arguments = UserInput(truncatingIfNeeded: words[1])
        environment = UserInput(truncatingIfNeeded: words[2])
    }
}

public struct Fexecve: CallDecoding {
    /// An `int`.
    public let file: Int32
    public let arguments: UserInput
    public let environment: UserInput
    public init(_ words: borrowing SyscallWords) throws(Errno) {
        file = Int32(truncatingIfNeeded: words[0])
        arguments = UserInput(truncatingIfNeeded: words[1])
        environment = UserInput(truncatingIfNeeded: words[2])
    }
}
