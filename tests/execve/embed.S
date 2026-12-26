/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because only the assembler takes a file in as it is: the probe of a new program's
 * start and what it writes on stock, which image/ExecveTest.swift runs and compares.
 */
	.section .rodata.kane_probe, "a", @progbits
	.globl	probe_program, probe_program_end, probe_transcript, probe_transcript_end
	.hidden	probe_program, probe_program_end, probe_transcript, probe_transcript_end
	.balign	16
probe_program:
	.incbin	"probe.elf"
probe_program_end:
probe_transcript:
	.incbin	PROBE_TRANSCRIPT
probe_transcript_end:
