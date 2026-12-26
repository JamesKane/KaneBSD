# SPDX-License-Identifier: BSD-2-Clause
# Terminals: the line discipline, the kernel's object around it, job control and the
# console's (docs/lld/vnode-layer.md, devfs and tmpfs; process-lifecycle.md, Groups and job
# control).
kane_swift_module(terminal-swift MODULE Terminal LAYER 5
  SOURCES Console.swift Discipline.swift Queues.swift TerminalFile.swift Termios.swift Tty.swift TtySteps.swift Width.swift
  IMPORTS foundation-swift arch-swift core-swift security-swift vfs-swift fs-devfs-swift process-swift signals-swift maps-swift C_IMPORTS CFoundation)
