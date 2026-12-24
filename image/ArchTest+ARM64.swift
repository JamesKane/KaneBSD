// SPDX-License-Identifier: BSD-2-Clause
#if arch(arm64)
import Arch
import ArchC
import KernelFoundation

/// What only this port can test, at every boot.
func testArch(_ loader: borrowing LoaderMetadata) {}
#endif
