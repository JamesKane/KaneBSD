// SPDX-License-Identifier: BSD-2-Clause
// Written by `./kb abi` from FreeBSD's sources. Do not edit.
//
// Macros that hold a cast or a call, which Swift does not import, or whose header is left out.

/// sys/linker.h
public enum LoaderRecord {
    public static var MODINFO_END: UInt64 { 0x0 }
    public static var MODINFO_NAME: UInt64 { 0x1 }
    public static var MODINFO_TYPE: UInt64 { 0x2 }
    public static var MODINFO_ADDR: UInt64 { 0x3 }
    public static var MODINFO_SIZE: UInt64 { 0x4 }
    public static var MODINFO_EMPTY: UInt64 { 0x5 }
    public static var MODINFO_ARGS: UInt64 { 0x6 }
    public static var MODINFO_METADATA: UInt64 { 0x8000 }
    public static var MODINFOMD_AOUTEXEC: UInt64 { 0x1 }
    public static var MODINFOMD_ELFHDR: UInt64 { 0x2 }
    public static var MODINFOMD_SSYM: UInt64 { 0x3 }
    public static var MODINFOMD_ESYM: UInt64 { 0x4 }
    public static var MODINFOMD_DYNAMIC: UInt64 { 0x5 }
    public static var MODINFOMD_MB2HDR: UInt64 { 0x6 }
    public static var MODINFOMD_ENVP: UInt64 { 0x6 }
    public static var MODINFOMD_HOWTO: UInt64 { 0x7 }
    public static var MODINFOMD_KERNEND: UInt64 { 0x8 }
    public static var MODINFOMD_SHDR: UInt64 { 0x9 }
    public static var MODINFOMD_CTORS_ADDR: UInt64 { 0xa }
    public static var MODINFOMD_CTORS_SIZE: UInt64 { 0xb }
    public static var MODINFOMD_FW_HANDLE: UInt64 { 0xc }
    public static var MODINFOMD_KEYBUF: UInt64 { 0xd }
    public static var MODINFOMD_FONT: UInt64 { 0xe }
    public static var MODINFOMD_SPLASH: UInt64 { 0xf }
    public static var MODINFOMD_SHTDWNSPLASH: UInt64 { 0x10 }
    public static var MODINFOMD_NOCOPY: UInt64 { 0x8000 }
    public static var MODINFOMD_DEPLIST: UInt64 { 0xc001 }
    public static var MODINFOMD_TPM_MEASURE: UInt64 { 0xc002 }
}
