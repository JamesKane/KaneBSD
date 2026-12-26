# SPDX-License-Identifier: BSD-2-Clause
# Processes, their tree and their signals. docs/lld/process-lifecycle.md has the design.
kane_swift_module(process-swift MODULE Processes LAYER 5
  SOURCES PendingSignals.swift Posting.swift SignalSteps.swift Process.swift ProcessState.swift ProcessTree.swift ProgramThread.swift SignalRecord.swift SignalState.swift
    TreeValues.swift ProcessId.swift TreeSteps.swift GroupSteps.swift WaitSteps.swift Groups.swift Wait.swift Terminals.swift
    Gather.swift Stop.swift LookAtAttention.swift ReturnToUser.swift Contract.swift Caller.swift
    CallServices.swift Deliver.swift
    ForkSteps.swift Fork.swift ExitSteps.swift Exit.swift Places.swift
    Random.swift ExecveArguments.swift ExecveSteps.swift ExecveLoad.swift Execve.swift StartProgram.swift
    CallSignals.swift CallThreads.swift Umtx.swift CallIdentity.swift CallReapers.swift
  IMPORTS foundation-swift arch-swift core-swift security-swift vfs-swift signals-swift elf-swift C_IMPORTS CFoundation)
