// SPDX-License-Identifier: BSD-2-Clause
// claim: A context passed `inout` costs nothing: a call that only hands it on is a plain jump.
// asm[arm64,-Osize]: probe b 0x
// no-asm[arm64,-Osize]: probe stp
import KernelFoundation
import ProbeC
func sleep(_ context: inout Sleepable) { event(1) }
@c func probe() {
    var context = unsafe Sleepable()
    sleep(&context)
}
