// SPDX-License-Identifier: BSD-2-Clause

/// The ports, named as FreeBSD's `uname -m` names them. Each is a preset and a build tree.
public enum ISA: String, CaseIterable, Sendable {
    case amd64, arm64, riscv64
}

public enum Optimisation: String, CaseIterable, Sendable {
    case none = "-Onone"
    case size = "-Osize"
}
