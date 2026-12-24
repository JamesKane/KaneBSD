// SPDX-License-Identifier: BSD-2-Clause
// claim: `T()` for a C structure writes its fields and not its padding, so old memory shows through.
// asm[amd64,-Osize]: probe movb %al, (%rdi)
// asm[arm64,-Osize]: probe strb wzr, [x0]
// no-asm[-Osize]: probe memset
import ProbeC
@c func probe(_ target: UnsafeMutablePointer<padded>, _ value: UInt64) {
    var new = padded()
    new.large = value
    unsafe target.pointee = new
}
