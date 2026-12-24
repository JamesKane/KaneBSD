// SPDX-License-Identifier: BSD-2-Clause
// claim: A function that is generic over its error passes a typed error through, and nothing is boxed.
// no-asm: probe swift_allocObject
enum Failure: Error { case code(Int32) }
func call<R, E: Error>(_ body: (Int) throws(E) -> R) throws(E) -> R { try body(1) }

@c func probe(_ n: Int32) -> Int32 {
    do throws(Failure) {
        return try call { (_) throws(Failure) -> Int32 in
            if n > 0 { throw .code(n) }
            return 0
        }
    } catch {
        switch error { case .code(let code): return code }
    }
}
