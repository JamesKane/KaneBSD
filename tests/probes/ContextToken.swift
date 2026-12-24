// SPDX-License-Identifier: BSD-2-Clause
// claim: A zero-sized ~Copyable token passed `borrowing` compiles to nothing: the call is a plain jump.
// asm[arm64,-Osize]: probe b 0x
// no-asm[arm64,-Osize]: probe stp
import ProbeC
struct Sleepable: ~Copyable { @unsafe init() {} }
func sleep(_ token: borrowing Sleepable) { event(1) }
@c func probe() {
    let token = unsafe Sleepable()
    sleep(token)
}
