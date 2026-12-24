// SPDX-License-Identifier: BSD-2-Clause
import ABI
import CFreeBSD

/// Builds a structure that ends in four bytes of padding over old bytes, and looks for them.
/// Here until M1 has a place for self-tests.
func paddingIsClean() -> Bool {
    var words = InlineArray<3, UInt64>(repeating: 0xaaaa_aaaa_aaaa_aaaa)
    // Sound: `words` is alive and used by nothing else for as long as the closure runs.
    let isBuilt = withUnsafeMutableBytes(of: &words) { memory in
        guard var record = unsafe Record<sigaltstack>(in: ZeroedBuffer(clearing: memory)) else { return false }
        record.fill { stack in
            stack.ss_size = 0x1122
            stack.ss_flags = -1
        }
        return record.bytes.byteCount == 24
    }
    return isBuilt && words[0] == 0 && words[1] == 0x1122 && words[2] == 0xffff_ffff
}
