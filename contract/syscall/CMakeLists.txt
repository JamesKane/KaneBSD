# SPDX-License-Identifier: BSD-2-Clause
# The system calls of the FreeBSD contract. docs/lld/syscall-path.md has the design.
kane_swift_module(system-calls-swift MODULE SystemCalls LAYER 6
  SOURCES Convention.swift Outcome.swift Decoding.swift decode/IdentityWords.swift decode/FileWords.swift decode/PathWords.swift decode/StatusWords.swift decode/DescriptorWords.swift decode/ExecveWords.swift
    SystemCall.swift calls/Identity.swift calls/Files.swift calls/Execve.swift calls/Support.swift
    calls/Paths.swift calls/Status.swift calls/Descriptors.swift calls/Control.swift calls/Capabilities.swift
    Enter.swift Switch.swift Missing.swift Hooks.swift
    calls/Process.swift calls/Signals.swift calls/Credentials.swift calls/Limits.swift calls/Threads.swift calls/Memory.swift
    decode/ProcessWords.swift decode/SignalWords.swift decode/CredentialWords.swift decode/ThreadWords.swift decode/MemoryWords.swift
  IMPORTS foundation-swift arch-swift core-swift security-swift vfs-swift process-swift signals-swift abi-swift terminal-swift signal-frame-swift maps-swift
  C_IMPORTS CFoundation CFreeBSD)
