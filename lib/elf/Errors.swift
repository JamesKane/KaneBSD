// SPDX-License-Identifier: BSD-2-Clause
import KernelFoundation

/// What is wrong with an executable. Each defect has stock's errno, and says whether stock
/// meets it before or after it has destroyed the old memory.
public enum ElfError: Error, Equatable, BitwiseCopyable, Sendable {
    /// Not the magic number of ELF.
    case magic
    /// Not 64-bit, little-endian, version 1.
    case identification
    /// Program headers of a size other than 56 bytes.
    case headerSize
    case version
    /// Not of this machine.
    case machine
    /// Neither an executable nor a shared object.
    case type
    /// The program headers' end is beyond the largest offset.
    case headersWrap
    case tooManyHeaders
    /// The program headers are not all in the file.
    case headersOutsideFile
    /// An offset that is negative as `off_t`.
    case negativeOffset
    /// A segment's alignment that is no power of two, or too large.
    case alignment
    /// The sum of the segments' sizes does not fit.
    case mapSizeOverflow
    case multipleInterpreters
    /// An interpreter's path shorter than 2 bytes or longer than 4096.
    case interpreterSize
    /// A path in the first page whose last byte is not zero.
    case interpreterUnterminated
    case interpreterOutsideFile
    /// `PT_GNU_STACK` without read and write.
    case stackProtection
    /// No ABI that we run.
    case unknownBrand
    /// The caller gave fewer bytes than were asked for.
    case shortBuffer

    // Stock meets these while it maps the program.

    /// A segment's bytes are not all in the file.
    case truncated
    case fileLargerThanMemory
    /// Two parts of the program on one page.
    case overlap
    /// A segment that may not be written, with a part of a page to copy.
    case unwritableTail
    case addressOverflow

    public var errno: Errno {
        switch self {
        case .magic, .identification, .headerSize, .version, .machine, .type, .headersWrap, .tooManyHeaders, .alignment,
             .mapSizeOverflow, .multipleInterpreters, .interpreterSize, .interpreterUnterminated, .stackProtection,
             .unknownBrand, .truncated, .fileLargerThanMemory, .addressOverflow:
            .ENOEXEC
        case .headersOutsideFile, .interpreterOutsideFile, .shortBuffer: .EIO
        case .negativeOffset, .overlap: .EINVAL
        case .unwritableTail: .EFAULT
        }
    }

    /// Stock finds it with the old memory gone, so the process ends with `SIGABRT`. Of an
    /// interpreter's file every defect is found that late, whatever this says.
    public var isAfterCommit: Bool {
        switch self {
        case .truncated, .fileLargerThanMemory, .overlap, .unwritableTail, .addressOverflow: true
        default: false
        }
    }
}
