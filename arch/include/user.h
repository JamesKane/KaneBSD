/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because Swift has no inline assembly, and because a C declaration fixes the names and
 * types of the assembly that programs are entered, left and copied by.
 * docs/lld/syscall-path.md, The steps, Memory of the program, and Registers that the kernel
 * does not use.
 */
#pragma once
#ifndef __ASSEMBLER__
#include <stdint.h>
#endif
#include "percpu.h"
#include "trapframe.h"

/*
 * What a thread keeps free at the top of its stack for the frame of its program, and the
 * two words that switching and alignment take above it. The frame is at the same place
 * however the thread came from the program (arch/UserEntry.swift).
 */
#define	USER_FRAME_RESERVE	320

/* amd64's vector of a frame that `syscall` made. No interrupt has it. */
#define	AMD64_SYSCALL_VECTOR	256
/* amd64's `flags` of a frame: every register is to be loaded from it on the way back. */
#define	AMD64_FRAME_FULL	1

/*
 * The boot tests' programs (arch/<isa>/programs.S): where their data page is in their
 * memory, and what is at which byte of it.
 */
#define	USER_DATA		0x410000
#define	USER_DATA_SPIN		256	/* how long to compute between two calls */
#define	USER_DATA_COUNT		264	/* counted by the program */
#define	USER_DATA_POINTER	272	/* arm64: TPIDR_EL0 */
#define	USER_DATA_CONTROL	280	/* MXCSR, FPCR, fcsr */
#define	USER_DATA_CONTROL_2	288	/* x87 control word, FPSR */
#define	USER_DATA_X87		296	/* what to load into %st0 */
#define	USER_DATA_HAS_AVX	304
#define	USER_DATA_STOP		312	/* not 0: the computing program ends */
#define	USER_DATA_VECTORS	512	/* what the vector registers are loaded with */
#define	USER_DATA_SEEN		1024	/* what they hold, stored before a call */
#define	USER_DATA_MORE		1536	/* MXCSR, x87's control word and %st0, %r11 */
#define	USER_DATA_FS		2048	/* what %fs:0 and %gs:0 are to read */
#define	USER_DATA_GS		2056
#define	USER_DATA_STACK		3072	/* a stack, where one is needed */
/* The system calls of the boot tests' programs. */
#define	USER_CALL_START		1
#define	USER_CALL_CHECK		2	/* amd64: back by `sysretq` */
#define	USER_CALL_CHECK_FULL	3	/* amd64: back by `iretq` */
#define	USER_CALL_CHECK_AGAIN	4
#define	USER_CALL_REPORT	5
#define	USER_CALL_DONE		6
#define	USER_CALL_CLOSED	7
#define	USER_CALL_UNREACHABLE	8
#define	USER_CALL_EDGE		9
#define	USER_CALL_REFUSED	10
#define	USER_CALL_FORK		11
#define	USER_CALL_VFORK		12
#define	USER_CALL_FORKED	13	/* by both, with what each got */
#define	USER_CALL_UNCHANGED	14	/* by the parent: what the child wrote is not its */
#define	USER_CALL_SHARED	15	/* by vfork's parent: what the child wrote is its */
#define	USER_CALL_UNKNOWN	999
/* The system calls of the signal tests' program. */
#define	USER_CALL_SIGNAL_START		20
#define	USER_CALL_SIGNAL_STEP		21
#define	USER_CALL_SIGNAL_HANDLER	22
#define	USER_CALL_SIGNAL_RETURN		23

#ifndef __ASSEMBLER__
static_assert(FRAME_SIZE + 16 + 16 <= USER_FRAME_RESERVE);

/* A switch: the registers that the kernel does not use. Interrupts are masked. */
void user_registers_save(void *_Nonnull area);
void user_registers_restore(const void *_Nonnull area);

/* Loads the frame and goes to the program. Interrupts are masked. */
[[noreturn]] void user_return(struct trap_frame *_Nonnull frame);

/*
 * The copy routines: the only code that opens the way to a program's memory, and closes it
 * again. They are in one section, which `user_copy_holds` knows, and have their fixups in
 * .fixups. Their addresses of the program's are checked by the caller to be in the user
 * half. 0: done. 1: a fault that was not made good.
 */
uint64_t user_copy(void *_Nonnull to, const void *_Nonnull from, uint64_t count);
/*
 * Up to and with the zero byte, of at most `count`. The length without the zero, -1 for a
 * fault, -2 where there is no zero among them.
 */
int64_t user_copy_string(void *_Nonnull to, uint64_t from, uint64_t count);
/* One aligned word, in one access. */
uint64_t user_load32(uint64_t from, uint32_t *_Nonnull to);
uint64_t user_load64(uint64_t from, uint64_t *_Nonnull to);
uint64_t user_store32(uint64_t to, uint32_t value);
uint64_t user_store64(uint64_t to, uint64_t value);
/*
 * 0: `*old` is what was there, and `desired` is there now if it was `expected`. 2: the same,
 * but the CPU lost its reservation and nothing was stored: try again.
 */
uint64_t user_compare_exchange32(uint64_t at, uint32_t expected, uint32_t desired, uint32_t *_Nonnull old);
uint64_t user_compare_exchange64(uint64_t at, uint64_t expected, uint64_t desired, uint64_t *_Nonnull old);

extern __attribute__((__visibility__("hidden"))) char usercopy_start[], usercopy_end[];

/* Whether the instruction at `address` is in a copy routine. */
static inline _Bool
user_copy_holds(uint64_t address)
{
	return (address >= (uint64_t)usercopy_start && address < (uint64_t)usercopy_end);
}

/*
 * The programs of the boot tests (arch/<isa>/programs.S), which the test copies into a
 * program's page: their first byte, the entries, and the end.
 */
extern __attribute__((__visibility__("hidden"))) char user_programs[], user_program_registers[],
    user_program_traps[], user_program_hostile[], user_program_spin[], user_program_edge[], user_program_fork[],
    user_programs_end[];

/* The program of the signal tests (arch/<isa>/signals.S), as above. */
extern __attribute__((__visibility__("hidden"))) char user_signals[], user_signals_handler[], user_signals_code[],
    user_signals_fault[], user_signals_illegal[], user_signals_end[];

static inline const char *_Nonnull
user_signal_program(int which)
{
	switch (which) {
	case 0: return (user_signals);
	case 1: return (user_signals_handler);
	case 2: return (user_signals_code);
	case 3: return (user_signals_fault);
	case 4: return (user_signals_illegal);
	default: return (user_signals_end);
	}
}

/* `sigcode` for the call tests' program. */
extern __attribute__((__visibility__("hidden"))) char user_sigcode[], user_sigcode_end[];

static inline const char *_Nonnull
user_sigcode_bytes(int end)
{
	return (end ? user_sigcode_end : user_sigcode);
}

/* Where the programs' data is in their own memory, for the assembly and the test. */
static inline const char *_Nonnull
user_program(int which)
{
	switch (which) {
	case 0: return (user_programs);
	case 1: return (user_program_registers);
	case 2: return (user_program_traps);
	case 3: return (user_program_hostile);
	case 4: return (user_program_spin);
	case 5: return (user_program_edge);
	case 6: return (user_program_fork);
	default: return (user_programs_end);
	}
}

#if defined(__x86_64__)
extern __attribute__((__visibility__("hidden"))) char amd64_syscall_entry[];
/* What trap.S and the copy routines read. Written once by the first CPU, the same on all. */
extern __attribute__((__visibility__("hidden"))) uint8_t amd64_has_smap;
extern __attribute__((__visibility__("hidden"))) uint8_t amd64_has_xsave;
extern __attribute__((__visibility__("hidden"))) uint64_t amd64_xcr0;

static inline void
amd64_set_features(_Bool smap, _Bool xsave, uint64_t xcr0)
{
	amd64_has_smap = smap;
	amd64_has_xsave = xsave;
	amd64_xcr0 = xcr0;
}

static inline uint64_t
amd64_syscall_address(void)
{
	return ((uint64_t)amd64_syscall_entry);
}

static inline void
amd64_write_cr4(uint64_t value)
{
	__asm__ volatile("movq %0, %%cr4" : : "r"(value) : "memory");
}

/* XCR0: which state XSAVE moves. Only with CR4.OSXSAVE. */
static inline void
amd64_write_xcr0(uint64_t value)
{
	__asm__ volatile("xsetbv" : : "c"(0), "a"((uint32_t)value), "d"((uint32_t)(value >> 32)));
}

/* RFLAGS.AC and .DF off, as the kernel's code has them. */
static inline void
amd64_clear_access_flags(void)
{
	if (amd64_has_smap)
		__asm__ volatile("clac" : : : "memory");
	__asm__ volatile("cld");
}

/* Whether the kernel can load from a program's page just now. */
static inline _Bool
user_access_is_open(void)
{
	uint64_t flags;

	__asm__ volatile("pushfq; popq %0" : "=r"(flags) : : "memory");
	return (amd64_has_smap && (flags & 0x40000) != 0);
}
#elif defined(__aarch64__)
extern __attribute__((__visibility__("hidden"))) uint8_t arm64_has_pan;

static inline uint64_t
arm64_memory_features_1(void)
{
	uint64_t value;

	__asm__ volatile("mrs %0, id_aa64mmfr1_el1" : "=r"(value));
	return (value);
}

static inline uint64_t
arm64_debug_features(void)
{
	uint64_t value;

	__asm__ volatile("mrs %0, id_aa64dfr0_el1" : "=r"(value));
	return (value);
}

/*
 * What a program at EL0 finds. FP and SIMD: CPACR_EL1.FPEN cannot allow them to a program
 * and not to the kernel, which is compiled without them. The counters, and no timer of the
 * kernel's. No performance monitor. TPIDRRO_EL0, which a program reads, holds nothing.
 */
static inline void
arm64_start_programs(_Bool has_pan, _Bool has_monitor)
{
	__asm__ volatile("msr cpacr_el1, %0" : : "r"((uint64_t)3 << 20));
	__asm__ volatile("msr cntkctl_el1, %0" : : "r"((uint64_t)3));
	__asm__ volatile("msr tpidrro_el0, xzr; msr tpidr_el0, xzr");
	if (has_monitor)
		__asm__ volatile("msr pmuserenr_el0, xzr");
	arm64_has_pan = has_pan;
	/* PSTATE.PAN, by its name in the system registers: closed from here on. */
	if (has_pan)
		__asm__ volatile("msr S3_0_C4_C2_3, %0" : : "r"((uint64_t)1 << 22) : "memory");
	__asm__ volatile("isb");
}

static inline void
arm64_write_tpidr_el0(uint64_t value)
{
	__asm__ volatile("msr tpidr_el0, %0" : : "r"(value));
}

static inline _Bool
user_access_is_open(void)
{
	uint64_t pan;

	if (!arm64_has_pan)
		return (0);
	__asm__ volatile("mrs %0, S3_0_C4_C2_3" : "=r"(pan) : : "memory");
	return ((pan & (1 << 22)) == 0);
}
#elif defined(__riscv)
/* A program may read the cycle, time and instruction counters, as on stock. */
static inline void
riscv_start_programs(void)
{
	__asm__ volatile("csrw scounteren, %0" : : "r"(7UL));
}

static inline _Bool
user_access_is_open(void)
{
	uint64_t status;

	__asm__ volatile("csrr %0, sstatus" : "=r"(status) : : "memory");
	return ((status & 0x40000) != 0);
}

/* The status that a program starts with is made from the kernel's. */
static inline uint64_t
riscv_read_status(void)
{
	uint64_t status;

	__asm__ volatile("csrr %0, sstatus" : "=r"(status));
	return (status);
}
#endif
#endif /* !__ASSEMBLER__ */
