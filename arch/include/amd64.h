/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * C, because Swift has no inline assembly, because assembly reads these layouts by offset,
 * and because it names the functions that are assembly or that assembly calls.
 */
#pragma once

#if defined(__x86_64__)

/* The selectors are stock's (sys/x86/include/segments.h): programs see them. */
#include "percpu.h"
#include "start.h"
#include "trapframe.h"

#define	AMD64_KERNEL_CS		0x20
#define	AMD64_KERNEL_SS		0x28
#define	AMD64_USER_SS		0x3b
#define	AMD64_USER_CS		0x43
#define	AMD64_TSS_SELECTOR	0x48
#define	AMD64_GDT_ENTRIES	13

/* A CPU's area: struct percpu, then its GDT, then its TSS. */
#define	AMD64_AREA_GDT		72
/* Four bytes past a multiple of 8, so that the stacks in the TSS are aligned. */
#define	AMD64_AREA_TSS		180
#define	AMD64_AREA_SIZE		288
#define	AMD64_TSS_SIZE		104

#define	AMD64_MSR_APIC_BASE	0x1b
#define	AMD64_MSR_PAT		0x277
#define	AMD64_MSR_EFER		0xc0000080
#define	AMD64_MSR_GS_BASE	0xc0000101
#define	AMD64_MSR_KERNEL_GS_BASE 0xc0000102

/* PA0 to PA3: WB, WC, UC-, UC. PA4 to PA7 the same, so that a PAT bit changes nothing. */
#define	AMD64_PAT_LOW		0x00070106
#define	AMD64_PAT_HIGH		0x00070106

#define	AMD64_EFER_LME		0x100
#define	AMD64_EFER_NXE		0x800
/* PE, MP, ET, NE, WP and PG. */
#define	AMD64_CR0		0x80010033
/* DE, PAE, MCE, PGE, OSFXSR and OSXMMEXCPT. */
#define	AMD64_CR4		0x6e8
/* SMEP and SMAP: nothing is prepared for them before there are programs. */
#define	AMD64_CR4_OFF		0x300000

#ifndef __ASSEMBLER__
#include <stddef.h>
#include <stdint.h>

struct __attribute__((__packed__)) amd64_tss {
	uint32_t	reserved0;
	uint64_t	rsp[3];
	uint64_t	reserved1;
	uint64_t	ist[7];
	uint64_t	reserved2;
	uint16_t	reserved3;
	uint16_t	iobase;
};
static_assert(sizeof(struct amd64_tss) == AMD64_TSS_SIZE);
static_assert(AMD64_AREA_GDT >= sizeof(struct percpu));
static_assert(AMD64_AREA_TSS >= AMD64_AREA_GDT + 8 * AMD64_GDT_ENTRIES);
static_assert(AMD64_AREA_SIZE >= AMD64_AREA_TSS + AMD64_TSS_SIZE);

/*
 * Fills the area of one CPU, which amd64_cpu_load then puts to use. `area` has
 * AMD64_AREA_SIZE bytes, aligned to 16. The four emergency stacks are those of double
 * fault, NMI, machine check and debug, in this order, each given by its end.
 */
static inline struct percpu *_Nonnull
amd64_area_init(void *_Nonnull area, uint32_t id, uint32_t hardware_id,
    uint64_t double_fault, uint64_t nmi, uint64_t machine_check, uint64_t debug)
{
	uint8_t *bytes = (uint8_t *)area;
	struct percpu *cpu = (struct percpu *)area;
	uint64_t *gdt = (uint64_t *)(bytes + AMD64_AREA_GDT);
	uint64_t tss = (uint64_t)(bytes + AMD64_AREA_TSS);
	uint64_t const tops[4] = { double_fault, nmi, machine_check, debug };
	struct amd64_tss state = { .iobase = AMD64_TSS_SIZE };

	for (int i = 0; i < 4; i++) {
		/* The handler finds its CPU's area where its stack starts. */
		*(struct percpu **)(tops[i] - 16) = cpu;
		state.ist[i] = tops[i] - 16;
	}
	__builtin_memcpy(bytes + AMD64_AREA_TSS, &state, sizeof(state));

	gdt[0] = 0;
	gdt[1] = 0;
	gdt[2] = 0x00cff3000000ffff;	/* user 32-bit %fs */
	gdt[3] = 0x00cff3000000ffff;	/* user 32-bit %gs */
	gdt[4] = 0x00af9b000000ffff;	/* kernel code */
	gdt[5] = 0x00cf93000000ffff;	/* kernel data */
	gdt[6] = 0x00cffb000000ffff;	/* user 32-bit code */
	gdt[7] = 0x00cff3000000ffff;	/* user data */
	gdt[8] = 0x00affb000000ffff;	/* user code */
	gdt[9] = (AMD64_TSS_SIZE - 1) | (tss & 0xffffff) << 16 |
	    (uint64_t)0x89 << 40 | (tss >> 24 & 0xff) << 56;
	gdt[10] = tss >> 32;
	gdt[11] = 0;
	gdt[12] = 0;

	*cpu = (struct percpu){
		.self = cpu,
		.id = id,
		.hardware_id_low = hardware_id,
		.port = (uint64_t *)(tss + offsetof(struct amd64_tss, rsp)),
		.emergency_stack_top = double_fault,
	};
	return (cpu);
}

/* One table serves every CPU. `stubs` is trap.S's: one of 16 bytes for each vector. */
static inline void
amd64_idt_fill(uint64_t *_Nonnull idt, uint64_t stubs)
{
	for (int vector = 0; vector < 256; vector++) {
		uint64_t at = stubs + 16 * (uint64_t)vector;
		/* Debug, NMI, double fault and machine check have stacks of their own. */
		uint64_t ist = vector == 8 ? 1 : vector == 2 ? 2 : vector == 18 ? 3 : vector == 1 ? 4 : 0;
		/* Programs may use int3 and into. */
		uint64_t dpl = vector == 3 || vector == 4 ? 3 : 0;

		idt[2 * vector] = (at & 0xffff) | (uint64_t)AMD64_KERNEL_CS << 16 | ist << 32 |
		    (0x8e | dpl << 5) << 40 | (at >> 16 & 0xffff) << 48;
		idt[2 * vector + 1] = at >> 32;
	}
}

/* Hidden: found relative to the code. */
#define	AMD64_SYMBOL extern __attribute__((__visibility__("hidden")))
AMD64_SYMBOL uint64_t amd64_idt[512];
AMD64_SYMBOL char amd64_trap_stubs[];
AMD64_SYMBOL char amd64_boot_area[];
AMD64_SYMBOL char amd64_emergency_stacks[];
/* Where the local APIC's page is mapped, or 0 while it is one to one. */
AMD64_SYMBOL uint64_t amd64_apic_page;
AMD64_SYMBOL struct start_block amd64_start_block;
AMD64_SYMBOL const uint64_t fixups_start[], fixups_end[];
AMD64_SYMBOL char amd64_user_iretq[];

/* Called by assembly. */
void trap_enter(struct trap_frame *_Nonnull frame);
/* Fills CPU 0's area and the vectors, and returns the area. Before there is %gs. */
void *_Nonnull amd64_boot_cpu(void);

/* Where a kernel page fault at `address` goes on, or 0 when it has no such place. */
static inline uint64_t
amd64_fixup(uint64_t address)
{
	for (const uint64_t *pair = fixups_start; pair < fixups_end; pair += 2)
		if (pair[0] == address)
			return (pair[1]);
	return (0);
}

static inline void *_Nonnull
amd64_boot_area_start(void)
{
	return (amd64_boot_area);
}

static inline void
amd64_idt_init(void)
{
	amd64_idt_fill(amd64_idt, (uint64_t)amd64_trap_stubs);
}

/* The end of CPU 0's emergency stack number `n`, 0 to 3. Slots, like every stack. */
static inline uint64_t
amd64_emergency_top(uint32_t n)
{
	return ((uint64_t)amd64_emergency_stacks + 32768 * (uint64_t)(n + 1));
}

static inline uint64_t
amd64_rdmsr(uint32_t msr)
{
	uint32_t low, high;

	__asm__ volatile("rdmsr" : "=a"(low), "=d"(high) : "c"(msr));
	return ((uint64_t)high << 32 | low);
}

static inline void
amd64_wrmsr(uint32_t msr, uint64_t value)
{
	__asm__ volatile("wrmsr" : : "c"(msr), "a"((uint32_t)value), "d"((uint32_t)(value >> 32))
	    : "memory");
}

struct amd64_cpuid {
	uint32_t eax, ebx, ecx, edx;
};

static inline struct amd64_cpuid
amd64_cpuid(uint32_t leaf, uint32_t subleaf)
{
	struct amd64_cpuid r;

	__asm__ volatile("cpuid" : "=a"(r.eax), "=b"(r.ebx), "=c"(r.ecx), "=d"(r.edx)
	    : "a"(leaf), "c"(subleaf));
	return (r);
}

/* This CPU's APIC id, as secondary_start finds it (start.S). */
static inline uint32_t
amd64_apic_id(void)
{
	if (amd64_cpuid(0, 0).eax >= 0xb) {
		struct amd64_cpuid topology = amd64_cpuid(0xb, 0);

		if (topology.ebx != 0)
			return (topology.edx);
	}
	return (amd64_cpuid(1, 0).ebx >> 24);
}

static inline uint64_t
amd64_rflags(void)
{
	uint64_t flags;

	__asm__ volatile("pushfq; popq %0" : "=r"(flags) : : "memory");
	return (flags);
}

static inline uint64_t
amd64_on_emergency_stack(void)
{
	uint64_t value;

	__asm__ volatile("movq %%gs:%c1, %0" : "=r"(value) : "i"(PERCPU_ON_EMERGENCY_STACK));
	return (value);
}

/* Loads a root, and forgets what is not global (CR4.PGE is set, and PCIDE is not). */
static inline void
amd64_write_cr3(uint64_t root)
{
	__asm__ volatile("movq %0, %%cr3" : : "r"(root) : "memory");
}

static inline void
amd64_invlpg(uint64_t address)
{
	__asm__ volatile("invlpg (%0)" : : "r"(address) : "memory");
}

/* Forgets every translation, global ones too: they go when CR4.PGE changes. */
static inline void
amd64_invalidate_all(void)
{
	uint64_t cr4;

	__asm__ volatile("movq %%cr4, %0" : "=r"(cr4));
	__asm__ volatile("movq %0, %%cr4" : : "r"(cr4 ^ 0x80) : "memory");
	__asm__ volatile("movq %0, %%cr4" : : "r"(cr4) : "memory");
}

/* The stores before this stay before whatever uses them. x86 needs no instruction. */
static inline void
amd64_compiler_barrier(void)
{
	__asm__ volatile("" : : : "memory");
}

/* `rdtsc` may run ahead of the instructions before it. */
static inline uint64_t
amd64_rdtsc_ordered(void)
{
	uint32_t low, high;

	__asm__ volatile("lfence; rdtsc" : "=a"(low), "=d"(high) : : "memory");
	return ((uint64_t)high << 32 | low);
}

static inline uint32_t
amd64_inl(uint16_t port)
{
	uint32_t value;

	__asm__ volatile("inl %1, %0" : "=a"(value) : "Nd"(port));
	return (value);
}

static inline uint8_t
amd64_inb(uint16_t port)
{
	uint8_t value;

	__asm__ volatile("inb %1, %0" : "=a"(value) : "Nd"(port));
	return (value);
}

static inline void
amd64_outb(uint16_t port, uint8_t value)
{
	__asm__ volatile("outb %0, %1" : : "a"(value), "Nd"(port));
}

/* Loads and stores of this CPU are done, and seen, before what follows. */
static inline void
amd64_full_fence(void)
{
	__asm__ volatile("mfence" : : : "memory");
}

static inline void
amd64_apic_moved(uint64_t address)
{
	amd64_apic_page = address;
}

/*
 * The local APIC, as far as starting a CPU needs it. The controller takes it over later.
 * A register is named by its offset in the APIC's page. In xAPIC mode that page is at the
 * physical address in the MSR, which the loader's tables map one to one, and the MTRRs
 * make uncached. The final table maps it elsewhere, which amd64_apic_moved tells.
 */
static inline volatile uint32_t *_Nonnull
amd64_apic_register(uint32_t offset)
{
	uint64_t page = amd64_apic_page;

	if (page == 0)
		page = amd64_rdmsr(AMD64_MSR_APIC_BASE) & 0x000ffffffffff000;
	return ((volatile uint32_t *)(page + offset));
}

/* 0: off. 1: xAPIC. 2: x2APIC. */
static inline uint32_t
amd64_apic_mode(void)
{
	uint64_t base = amd64_rdmsr(AMD64_MSR_APIC_BASE);

	return ((base & 0x800) == 0 ? 0 : (base & 0x400) == 0 ? 1 : 2);
}

static inline uint32_t
amd64_apic_read(uint32_t offset)
{
	if (amd64_apic_mode() == 2)
		return ((uint32_t)amd64_rdmsr(0x800 + offset / 16));
	return (*amd64_apic_register(offset));
}

static inline void
amd64_apic_write(uint32_t offset, uint32_t value)
{
	if (amd64_apic_mode() == 2)
		amd64_wrmsr(0x800 + offset / 16, value);
	else
		*amd64_apic_register(offset) = value;
}

/* Sends an inter-processor interrupt. False when it was not taken after a while. */
static inline _Bool
amd64_apic_send(uint32_t destination, uint32_t command)
{
	if (amd64_apic_mode() == 2) {
		/*
		 * A write of this MSR does not wait for earlier stores, which the other CPU
		 * must see. QEMU does not show this.
		 */
		__asm__ volatile("mfence; lfence" : : : "memory");
		amd64_wrmsr(0x830, (uint64_t)destination << 32 | command);
		return (1);
	}
	*amd64_apic_register(0x310) = destination << 24;
	__asm__ volatile("" : : : "memory");
	*amd64_apic_register(0x300) = command;
	for (uint32_t i = 0; i < 10000000; i++) {
		if ((*amd64_apic_register(0x300) & 0x1000) == 0)
			return (1);
		__asm__ volatile("pause");
	}
	return (0);
}

/* start.S: what a CPU that starts in real mode runs, copied to a page below 1 MiB. */
void amd64_start_install(void *_Nonnull page, uint64_t page_physical, uint64_t root_physical);

/* The block is the CPU's that claims it first: see struct start_block. */
static inline void
amd64_start_prepare(uint64_t hardware_id, uint64_t stack_top, struct percpu *_Nonnull area)
{
	amd64_start_block.stack_top = stack_top;
	amd64_start_block.area = area;
	__atomic_store_n(&amd64_start_block.expected, hardware_id, __ATOMIC_RELEASE);
}

static inline _Bool
amd64_start_give_up(uint64_t hardware_id)
{
	/* A failed exchange leaves in `hardware_id` what is there: NONE if it was given up before. */
	return (__atomic_compare_exchange_n(&amd64_start_block.expected, &hardware_id, START_NONE,
	    0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE) || hardware_id == START_NONE);
}

static inline uint64_t
amd64_start_expected(void)
{
	return (__atomic_load_n(&amd64_start_block.expected, __ATOMIC_ACQUIRE));
}

/*
 * For the test of programs' tables: the kernel's loads and stores of a program's pages,
 * which CR4.SMAP forbids while it is set. Nothing sets it yet.
 */
static inline uint64_t
amd64_open_user_access(void)
{
	uint64_t cr4;

	__asm__ volatile("movq %%cr4, %0" : "=r"(cr4));
	if ((cr4 & 0x200000) != 0)
		__asm__ volatile("stac" : : : "memory");
	return (cr4 & 0x200000);
}

static inline void
amd64_close_user_access(uint64_t opened)
{
	if (opened != 0)
		__asm__ volatile("clac" : : : "memory");
}

/* For testArch: probe.S, and what it shares with the test. */
AMD64_SYMBOL uint64_t amd64_probe_in[15], amd64_probe_out[15];
AMD64_SYMBOL uint64_t amd64_probe_resume_at, amd64_probe_stack_at, amd64_probe_bad_stack;
AMD64_SYMBOL uint64_t amd64_probe_seen, amd64_probe_spins;
AMD64_SYMBOL char amd64_test_memory[];
AMD64_SYMBOL char amd64_user_code[], amd64_user_code_end[];

/* Loads the 15 registers from amd64_probe_in, does `kind`, and stores them. */
void amd64_probe(uint64_t kind);
/* Goes to user mode by the exit path. Returns when a handler sends the frame back. */
void amd64_enter_user(uint64_t rip, uint64_t rsp);
/* Switches with every preserved register set from `base`, and checks them. ~0: one changed. */
uint64_t amd64_switch_probe(uint64_t save_sp, uint64_t other_save_sp, uint64_t previous, uint64_t base);
/* The word at `address`, or ~0 by way of .fixups when reading it faults. */
uint64_t amd64_probe_fetch(uint64_t address);

#define	AMD64_WORD(name)						\
static inline uint64_t							\
amd64_get_##name(void)							\
{									\
	return (*(volatile uint64_t *)&amd64_probe_##name);		\
}									\
static inline void							\
amd64_set_##name(uint64_t value)					\
{									\
	*(volatile uint64_t *)&amd64_probe_##name = value;		\
}
AMD64_WORD(resume_at)
AMD64_WORD(stack_at)
AMD64_WORD(bad_stack)
AMD64_WORD(seen)
AMD64_WORD(spins)
#undef AMD64_WORD

/* Register `n` of the 15, in the order of the trap frame. */
static inline void
amd64_set_in(uint32_t n, uint64_t value)
{
	((volatile uint64_t *)amd64_probe_in)[n] = value;
}

static inline uint64_t
amd64_get_in(uint32_t n)
{
	return (((volatile uint64_t *)amd64_probe_in)[n]);
}

static inline uint64_t
amd64_get_out(uint32_t n)
{
	return (((volatile uint64_t *)amd64_probe_out)[n]);
}

static inline uint64_t
amd64_test_memory_address(void)
{
	return ((uint64_t)amd64_test_memory);
}

static inline uint64_t
amd64_user_code_address(void)
{
	return ((uint64_t)amd64_user_code);
}

static inline uint64_t
amd64_user_code_size(void)
{
	return ((uint64_t)(amd64_user_code_end - amd64_user_code));
}

static inline uint64_t
amd64_user_iretq_address(void)
{
	return ((uint64_t)amd64_user_iretq);
}
#endif /* !__ASSEMBLER__ */
#endif /* __x86_64__ */
