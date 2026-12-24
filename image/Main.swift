// SPDX-License-Identifier: BSD-2-Clause
import ArchC

/// Where every port's entry code arrives, on a stack and with interrupts off.
@c @implementation
public func kernel_main() -> Never {
    while true { cpu_wait() }
}
