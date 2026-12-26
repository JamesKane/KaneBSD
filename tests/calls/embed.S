/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because only the assembler takes a file in as it is: the call tests' program and
 * what it writes on stock, which image/CallTest.swift runs and compares.
 */
	.section .rodata.kane_calls, "a", @progbits
	.globl	calls_program, calls_program_end, calls_transcript, calls_transcript_end
	.hidden	calls_program, calls_program_end, calls_transcript, calls_transcript_end
	.balign	16
calls_program:
	.incbin	"calls.elf"
calls_program_end:
calls_transcript:
	.incbin	CALLS_TRANSCRIPT
calls_transcript_end:
