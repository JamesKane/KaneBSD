// SPDX-License-Identifier: BSD-2-Clause
#if arch(riscv64)
import Arch
import ArchC
import KernelFoundation

/// What only this port can test, at every boot.
func testArch(_ loader: borrowing LoaderMetadata) {}
#endif
