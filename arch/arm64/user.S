/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * Assembly, because the copy routines must be their own code, with a fixup at each
 * instruction that touches a program's memory, and because the registers that the kernel
 * does not use have no name in Swift (arch/include/user.h).
 */
	/* The kernel is compiled without them. Only this file names them. */
	.arch_extension fp
	.arch_extension simd

/* The area: q0 to q31, then FPCR, FPSR and TPIDR_EL0. */
#define	AREA_FPCR	512
#define	AREA_FPSR	520
#define	AREA_TPIDR	528

	.section .text.user_registers, "ax", %progbits
	.globl	user_registers_save
	.hidden	user_registers_save
	.type	user_registers_save, %function
user_registers_save:
	stp	q0, q1, [x0, #0]
	stp	q2, q3, [x0, #32]
	stp	q4, q5, [x0, #64]
	stp	q6, q7, [x0, #96]
	stp	q8, q9, [x0, #128]
	stp	q10, q11, [x0, #160]
	stp	q12, q13, [x0, #192]
	stp	q14, q15, [x0, #224]
	stp	q16, q17, [x0, #256]
	stp	q18, q19, [x0, #288]
	stp	q20, q21, [x0, #320]
	stp	q22, q23, [x0, #352]
	stp	q24, q25, [x0, #384]
	stp	q26, q27, [x0, #416]
	stp	q28, q29, [x0, #448]
	stp	q30, q31, [x0, #480]
	mrs	x1, fpcr
	mrs	x2, fpsr
	str	x1, [x0, #AREA_FPCR]
	str	x2, [x0, #AREA_FPSR]
	mrs	x1, tpidr_el0
	str	x1, [x0, #AREA_TPIDR]
	ret
	.size	user_registers_save, . - user_registers_save

	.globl	user_registers_restore
	.hidden	user_registers_restore
	.type	user_registers_restore, %function
user_registers_restore:
	ldp	q0, q1, [x0, #0]
	ldp	q2, q3, [x0, #32]
	ldp	q4, q5, [x0, #64]
	ldp	q6, q7, [x0, #96]
	ldp	q8, q9, [x0, #128]
	ldp	q10, q11, [x0, #160]
	ldp	q12, q13, [x0, #192]
	ldp	q14, q15, [x0, #224]
	ldp	q16, q17, [x0, #256]
	ldp	q18, q19, [x0, #288]
	ldp	q20, q21, [x0, #320]
	ldp	q22, q23, [x0, #352]
	ldp	q24, q25, [x0, #384]
	ldp	q26, q27, [x0, #416]
	ldp	q28, q29, [x0, #448]
	ldp	q30, q31, [x0, #480]
	ldr	x1, [x0, #AREA_FPCR]
	ldr	x2, [x0, #AREA_FPSR]
	msr	fpcr, x1
	msr	fpsr, x2
	ldr	x1, [x0, #AREA_TPIDR]
	msr	tpidr_el0, x1
	ret
	.size	user_registers_restore, . - user_registers_restore

/* PSTATE.PAN, by its name in the system registers, where the CPU has it. Changes x9. */
	.macro	open_access
	adrp	x9, arm64_has_pan
	ldrb	w9, [x9, :lo12:arm64_has_pan]
	cbz	w9, .Lopen\@
	msr	S3_0_C4_C2_3, xzr
.Lopen\@:
	.endm
	.macro	close_access
	adrp	x9, arm64_has_pan
	ldrb	w9, [x9, :lo12:arm64_has_pan]
	cbz	w9, .Lclose\@
	mov	x9, #(1 << 22)
	msr	S3_0_C4_C2_3, x9
.Lclose\@:
	.endm

/* A fault of the instruction at `from` goes on at `to`. */
	.macro	fixup from, to
	.pushsection .fixups, "a", %progbits
	.balign	8
	.quad	\from, \to
	.popsection
	.endm

	.section .text.usercopy, "ax", %progbits
	.globl	usercopy_start
	.hidden	usercopy_start
usercopy_start:

/* x0: to, x1: from, x2: count. A faulting access leaves its base as it was. */
	.globl	user_copy
	.hidden	user_copy
	.type	user_copy, %function
user_copy:
	open_access
1:	cmp	x2, #8
	b.lo	4f
2:	ldr	x3, [x1], #8
3:	str	x3, [x0], #8
	sub	x2, x2, #8
	b	1b
4:	cbz	x2, 7f
5:	ldrb	w3, [x1], #1
6:	strb	w3, [x0], #1
	sub	x2, x2, #1
	b	4b
7:	mov	x0, #0
8:	close_access
	ret
9:	mov	x0, #1
	b	8b
	fixup	2b, 9b
	fixup	3b, 9b
	fixup	5b, 9b
	fixup	6b, 9b
	.size	user_copy, . - user_copy

	.globl	user_copy_string
	.hidden	user_copy_string
	.type	user_copy_string, %function
user_copy_string:
	open_access
	mov	x3, #0
1:	cmp	x3, x2
	b.eq	4f
2:	ldrb	w4, [x1, x3]
	strb	w4, [x0, x3]
	cbz	w4, 3f
	add	x3, x3, #1
	b	1b
3:	mov	x0, x3
6:	close_access
	ret
4:	mov	x0, #-2
	b	6b
5:	mov	x0, #-1
	b	6b
	fixup	2b, 5b
	.size	user_copy_string, . - user_copy_string

	.macro	load name, r
	.globl	\name
	.hidden	\name
	.type	\name, %function
\name:
	open_access
1:	ldr	\r\()2, [x0]
	str	\r\()2, [x1]
	mov	x0, #0
2:	close_access
	ret
3:	mov	x0, #1
	b	2b
	fixup	1b, 3b
	.size	\name, . - \name
	.endm
	load	user_load32, w
	load	user_load64, x

	.macro	store name, r
	.globl	\name
	.hidden	\name
	.type	\name, %function
\name:
	open_access
1:	str	\r\()1, [x0]
	mov	x0, #0
2:	close_access
	ret
3:	mov	x0, #1
	b	2b
	fixup	1b, 3b
	.size	\name, . - \name
	.endm
	store	user_store32, w
	store	user_store64, x

/*
 * x0: at, x1: expected, x2: desired, x3: old. One attempt, so that a program that writes
 * the word without end cannot keep the kernel here. Acquiring and releasing, as a lock of
 * a program's needs, and as amd64's locked instruction is. QEMU does not check it.
 */
	.macro	compare_exchange name, r
	.globl	\name
	.hidden	\name
	.type	\name, %function
\name:
	open_access
	mov	x6, #0
1:	ldaxr	\r\()4, [x0]
	cmp	\r\()4, \r\()1
	b.ne	3f
2:	stlxr	w5, \r\()2, [x0]
	cbz	w5, 3f
	mov	x6, #2
3:	str	\r\()4, [x3]
	mov	x0, x6
4:	close_access
	ret
5:	mov	x0, #1
	b	4b
	fixup	1b, 5b
	fixup	2b, 5b
	.size	\name, . - \name
	.endm
	compare_exchange user_compare_exchange32, w
	compare_exchange user_compare_exchange64, x

	.globl	usercopy_end
	.hidden	usercopy_end
usercopy_end:

	.section .data.arm64_has_pan, "aw", %progbits
	.globl	arm64_has_pan
	.hidden	arm64_has_pan
arm64_has_pan:
	.byte	0
	.section .note.GNU-stack, "", %progbits
