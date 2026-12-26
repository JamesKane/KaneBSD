/*
 * SPDX-License-Identifier: BSD-2-Clause
 *
 * What a handler sees of its signal's frame on stock FreeBSD, and what sigreturn,
 * sigaltstack, sigfastblock and the signals of faults answer. Nothing that varies from
 * run to run is printed: distances, flags, codes and alignment. tests/oracle/signals.sh
 * records it, and contract/program/Tests and the boot tests check against it.
 *
 * C, because it runs on stock FreeBSD.
 */
#include <sys/param.h>
#include <sys/types.h>
#include <sys/mman.h>
#include <sys/signalvar.h>
#include <sys/syscall.h>
#include <sys/ucontext.h>
#include <sys/wait.h>

#include <machine/sigframe.h>

#include <errno.h>
#include <fcntl.h>
#include <setjmp.h>
#include <signal.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define	N(value)	((unsigned long)(value))

/* The registers at a handler's first instruction, and then the handler. */
unsigned long at_entry[8];
void (*handler_in_c)(int, siginfo_t *, void *);
void entry_of_handler(int, siginfo_t *, void *);
/* The stack pointer at the last kill(2) of raise_at(). */
unsigned long at_call;

#if defined(__x86_64__)
__asm__(
    "	.text\n"
    "	.globl	entry_of_handler\n"
    "entry_of_handler:\n"
    "	movq	%rsp, at_entry(%rip)\n"
    "	movq	%rdi, at_entry+8(%rip)\n"
    "	movq	%rsi, at_entry+16(%rip)\n"
    "	movq	%rdx, at_entry+24(%rip)\n"
    "	movq	%rcx, at_entry+32(%rip)\n"
    "	movq	(%rsp), %rax\n"
    "	movq	%rax, at_entry+40(%rip)\n"
    "	pushfq\n"
    "	popq	%rax\n"
    "	movq	%rax, at_entry+48(%rip)\n"
    "	jmpq	*handler_in_c(%rip)\n");

static void
raise_at(int sig)
{
	long number = SYS_kill, pid = getpid();

	__asm__ volatile(
	    "movq %%rsp, at_call(%%rip)\n\t"
	    "std\n\t"
	    "syscall\n\t"
	    "cld"
	    : "+a"(number) : "D"(pid), "S"((long)sig) : "rcx", "r11", "r8", "r9", "r10", "rdx", "memory", "cc");
}
#elif defined(__aarch64__)
__asm__(
    "	.text\n"
    "	.globl	entry_of_handler\n"
    "entry_of_handler:\n"
    "	adrp	x9, at_entry\n"
    "	add	x9, x9, :lo12:at_entry\n"
    "	mov	x10, sp\n"
    "	stp	x10, x0, [x9]\n"
    "	stp	x1, x2, [x9, #16]\n"
    "	stp	x8, x30, [x9, #32]\n"
    "	adrp	x9, handler_in_c\n"
    "	ldr	x9, [x9, :lo12:handler_in_c]\n"
    "	br	x9\n");

static void
raise_at(int sig)
{
	register long x0 __asm__("x0") = getpid();
	register long x1 __asm__("x1") = sig;
	register long x8 __asm__("x8") = SYS_kill;

	__asm__ volatile(
	    "mov x9, sp\n\t"
	    "adrp x10, at_call\n\t"
	    "str x9, [x10, :lo12:at_call]\n\t"
	    "svc #0"
	    : "+r"(x0), "+r"(x1) : "r"(x8) : "x9", "x10", "memory", "cc");
}
#elif defined(__riscv)
__asm__(
    "	.text\n"
    "	.globl	entry_of_handler\n"
    "entry_of_handler:\n"
    "	lla	t0, at_entry\n"
    "	sd	sp, 0(t0)\n"
    "	sd	a0, 8(t0)\n"
    "	sd	a1, 16(t0)\n"
    "	sd	a2, 24(t0)\n"
    "	sd	ra, 32(t0)\n"
    "	ld	t1, handler_in_c\n"
    "	jr	t1\n");

static void
raise_at(int sig)
{
	register long a0 __asm__("a0") = getpid();
	register long a1 __asm__("a1") = sig;
	register long t0 __asm__("t0") = SYS_kill;

	__asm__ volatile(
	    "mv t1, sp\n\t"
	    "sd t1, at_call, t2\n\t"
	    "ecall"
	    : "+r"(a0), "+r"(a1), "+r"(t0) : : "t1", "t2", "memory");
}
#endif

static void
catch(int sig, void (*handler)(int, siginfo_t *, void *), int flags, const sigset_t *mask)
{
	struct sigaction action;

	memset(&action, 0, sizeof(action));
	handler_in_c = handler;
	action.sa_sigaction = entry_of_handler;
	action.sa_flags = flags | SA_SIGINFO;
	if (mask != NULL)
		action.sa_mask = *mask;
	if (sigaction(sig, &action, NULL) != 0)
		printf("F sigaction errno %d\n", errno);
}

static unsigned long
mask_now(void)
{
	sigset_t mask;

	sigprocmask(SIG_BLOCK, NULL, &mask);
	return (mask.__bits[0]);
}

/* The frame's layout, for a signal that interrupts a system call. */
static ucontext_t kept;

static void
layout(int sig, siginfo_t *info, void *context)
{
	ucontext_t *uc = context;
	mcontext_t *mc = &uc->uc_mcontext;
	struct sigframe *frame;

	memcpy(&kept, uc, sizeof(kept));
	printf("F layout sig %d code %#x errno %d status %d value %lu\n", info->si_signo, info->si_code,
	    info->si_errno, info->si_status, N(info->si_value.sival_ptr));
	printf("F layout sizes sigframe %zu ucontext %zu mcontext %zu siginfo %zu\n", sizeof(struct sigframe),
	    sizeof(ucontext_t), sizeof(mcontext_t), sizeof(siginfo_t));
	frame = (struct sigframe *)((char *)uc - offsetof(struct sigframe, sf_uc));
	printf("F layout frame sp %ld align %lu info %ld context %ld\n", (long)(at_entry[0] - (uintptr_t)frame),
	    N((uintptr_t)frame % 16), (long)((char *)info - (char *)frame), (long)((char *)uc - (char *)frame));
	printf("F layout mask %#lx %#lx link %d flags %d stack sp %lu size %lu flags %#x\n",
	    N(uc->uc_sigmask.__bits[0]), N(mask_now()), uc->uc_link != NULL, uc->uc_flags,
	    N(uc->uc_stack.ss_sp), N(uc->uc_stack.ss_size), uc->uc_stack.ss_flags);
#if defined(__x86_64__)
	printf("F amd64 entry rdi %lu rsi-info %lu rdx-context %lu rcx-is-addr %d ahu-is-handler %d tf-df %lu\n",
	    N(at_entry[1]), N(at_entry[2] - (uintptr_t)info), N(at_entry[3] - (uintptr_t)uc),
	    at_entry[4] == (uintptr_t)info->si_addr, (uintptr_t)frame->sf_ahu.sf_action == (uintptr_t)entry_of_handler,
	    N(at_entry[6] & 0x500));
	printf("F amd64 context rsp %ld onstack %ld flags %#x len %ld fpformat %#lx ownedfp %#lx rax %ld df %lu\n",
	    (long)(mc->mc_rsp - at_call), (long)mc->mc_onstack, mc->mc_flags, (long)mc->mc_len,
	    N(mc->mc_fpformat), N(mc->mc_ownedfp), (long)mc->mc_rax, N(mc->mc_rflags & 0x400));
	printf("F amd64 selectors cs %#lx ss %#lx ds %#x es %#x fs %#x gs %#x\n", N(mc->mc_cs), N(mc->mc_ss),
	    mc->mc_ds, mc->mc_es, mc->mc_fs, mc->mc_gs);
	/* The area is aligned down, by less than its alignment. */
	printf("F amd64 xsave len %lu below-redzone %d align %lu above-frame %lu fsbase %d\n",
	    N(mc->mc_xfpustate_len), mc->mc_rsp - 128 - mc->mc_xfpustate - mc->mc_xfpustate_len < 64,
	    N(mc->mc_xfpustate % 64), N(mc->mc_xfpustate - (uintptr_t)frame - sizeof(struct sigframe)),
	    mc->mc_fsbase != 0);
#elif defined(__aarch64__)
	printf("F arm64 entry x0 %lu x1-info %lu x2-context %lu x8-is-handler %d\n", N(at_entry[1]),
	    N(at_entry[2] - (uintptr_t)info), N(at_entry[3] - (uintptr_t)uc), at_entry[4] == (uintptr_t)entry_of_handler);
	printf("F arm64 context sp %ld flags %#x x0 %ld spsr-mode %lu ptr-after-frame %lu below-sp %lu fpflags %#x\n",
	    (long)(mc->mc_gpregs.gp_sp - at_call), mc->mc_flags, (long)mc->mc_gpregs.gp_x[0],
	    N(mc->mc_gpregs.gp_spsr & 0x3df), N(mc->mc_ptr - (uintptr_t)frame - sizeof(struct sigframe)),
	    N(mc->mc_gpregs.gp_sp - mc->mc_ptr), mc->mc_fpregs.fp_flags);
	{
		struct arm64_reg_context *end = (void *)mc->mc_ptr;

		printf("F arm64 end id %#x size %u esr %lu\n", end->ctx_id, end->ctx_size, N(mc->mc_esr));
	}
#elif defined(__riscv)
	printf("F riscv64 entry a0 %lu a1-info %lu a2-context %lu\n", N(at_entry[1]),
	    N(at_entry[2] - (uintptr_t)info), N(at_entry[3] - (uintptr_t)uc));
	printf("F riscv64 context sp %ld flags %#x a0 %ld t0 %ld ptr-after-frame %lu below-sp %lu fpflags %#x\n",
	    (long)(mc->mc_gpregs.gp_sp - at_call), mc->mc_flags, (long)mc->mc_gpregs.gp_a[0],
	    (long)mc->mc_gpregs.gp_t[0], N(mc->mc_ptr - (uintptr_t)frame - sizeof(struct sigframe)),
	    N(mc->mc_gpregs.gp_sp - mc->mc_ptr), mc->mc_fpregs.fp_flags);
	{
		struct riscv_reg_context *end = (void *)mc->mc_ptr;

		printf("F riscv64 end id %#x size %u\n", end->ctx_id, end->ctx_size);
	}
#endif
}

/* The floating point state that a handler starts with, and what it may change. */
static void
floating(int sig, siginfo_t *info, void *context)
{
	ucontext_t *uc = context;
	unsigned long vector = 0, control = 0;

#if defined(__x86_64__)
	uint32_t mxcsr;

	__asm__ volatile("movq %%xmm7, %0\n\tstmxcsr %1" : "=r"(vector), "=m"(mxcsr));
	control = mxcsr;
	printf("F floating handler vector %#lx control %#lx\n", vector, control);
	printf("F floating context vector %#lx\n",
	    N(*(uint64_t *)((char *)uc->uc_mcontext.mc_fpstate + 160 + 7 * 16)));
	*(uint64_t *)((char *)uc->uc_mcontext.mc_fpstate + 160 + 7 * 16) = 0x2222;
#elif defined(__aarch64__)
	__asm__ volatile("fmov %0, d7\n\tmrs %1, fpcr" : "=r"(vector), "=r"(control));
	printf("F floating handler vector %#lx control %#lx\n", vector, control);
	printf("F floating context vector %#lx\n", N(uc->uc_mcontext.mc_fpregs.fp_q[7]));
	uc->uc_mcontext.mc_fpregs.fp_q[7] = 0x2222;
#elif defined(__riscv)
	__asm__ volatile("fmv.x.d %0, fs0\n\tfrcsr %1" : "=r"(vector), "=r"(control));
	printf("F floating handler vector %#lx control %#lx\n", vector, control);
	printf("F floating context vector %#lx\n", N(uc->uc_mcontext.mc_fpregs.fp_x[8][0]));
	uc->uc_mcontext.mc_fpregs.fp_x[8][0] = 0x2222;
#endif
}

static void
floating_test(void)
{
	unsigned long vector = 0x1111, after = 0;
	long pid = getpid();

	catch(SIGUSR1, floating, 0, NULL);
#if defined(__x86_64__)
	long number = SYS_kill;
	uint32_t mxcsr = 0x3f80;

	__asm__ volatile(
	    "ldmxcsr %4\n\t"
	    "movq %3, %%xmm7\n\t"
	    "syscall\n\t"
	    "movq %%xmm7, %1"
	    : "+a"(number), "=r"(after) : "D"(pid), "r"(vector), "m"(mxcsr), "S"((long)SIGUSR1)
	    : "rcx", "r11", "rdx", "r8", "r9", "r10", "xmm7", "memory", "cc");
	mxcsr = 0x1f80;
	__asm__ volatile("ldmxcsr %0" : : "m"(mxcsr));
#elif defined(__aarch64__)
	register long x0 __asm__("x0") = pid;
	register long x1 __asm__("x1") = SIGUSR1;
	register long x8 __asm__("x8") = SYS_kill;

	__asm__ volatile(
	    "mov x9, #0x400000\n\t"
	    "msr fpcr, x9\n\t"
	    "fmov d7, %3\n\t"
	    "svc #0\n\t"
	    "fmov %2, d7\n\t"
	    "msr fpcr, xzr"
	    : "+r"(x0), "+r"(x1), "=r"(after) : "r"(vector), "r"(x8) : "x9", "v7", "memory", "cc");
#elif defined(__riscv)
	register long a0 __asm__("a0") = pid;
	register long a1 __asm__("a1") = SIGUSR1;
	register long t0 __asm__("t0") = SYS_kill;

	__asm__ volatile(
	    "csrwi frm, 2\n\t"
	    "fmv.d.x fs0, %4\n\t"
	    "ecall\n\t"
	    "fmv.x.d %3, fs0\n\t"
	    "csrwi frm, 0"
	    : "+r"(a0), "+r"(a1), "+r"(t0), "=r"(after) : "r"(vector) : "fs0", "memory");
#endif
#if defined(__riscv)
	/*
	 * Stock riscv64 writes what the handler changed to the thread's saved state, and not to
	 * the registers, so what is seen here depends on whether it was switched meanwhile.
	 */
	(void)after;
#else
	printf("F floating after %#lx\n", after);
#endif
}

/* Nested signals, SA_NODEFER and SA_RESETHAND. */
static volatile int depth;
static uintptr_t outer_frame;

static void
nested(int sig, siginfo_t *info, void *context)
{
	ucontext_t *uc = context;
	struct sigaction now;
	int level = ++depth;

	sigaction(sig, NULL, &now);
	printf("F nested sig %d depth %d mask %#lx saved %#lx default %d flags %#x\n", sig, level, mask_now(),
	    N(uc->uc_sigmask.__bits[0]), now.sa_handler == SIG_DFL, now.sa_flags);
	if (level == 1) {
		outer_frame = at_entry[0];
		raise_at(SIGUSR2);
		if ((now.sa_flags & SA_NODEFER) != 0)
			raise_at(sig);
		printf("F nested inner-below %d depth %d\n", at_entry[0] < outer_frame, depth);
	}
	depth--;
}

static void
nested_test(void)
{
	sigset_t mask;

	sigemptyset(&mask);
	sigaddset(&mask, SIGHUP);
	catch(SIGUSR2, nested, 0, NULL);
	catch(SIGUSR1, nested, 0, &mask);
	raise_at(SIGUSR1);
	printf("F nested after mask %#lx\n", mask_now());
	catch(SIGUSR1, nested, SA_NODEFER, NULL);
	raise_at(SIGUSR1);
	catch(SIGUSR1, nested, SA_RESETHAND, NULL);
	depth = 1;
	raise_at(SIGUSR1);
	depth = 0;
}

/* The alternate stack. */
static char alternate[65536] __aligned(64);
static uintptr_t first_entry;

static void
stack_report(const char *what, int error, const stack_t *ss)
{

	printf("F stack %s error %d sp %d size %lu flags %#x\n", what, error,
	    ss->ss_sp == alternate ? 1 : ss->ss_sp == NULL ? 0 : 2, N(ss->ss_size), ss->ss_flags);
}

static void
on_alternate(int sig, siginfo_t *info, void *context)
{
	ucontext_t *uc = context;
	stack_t old, new = { .ss_sp = alternate, .ss_size = sizeof(alternate), .ss_flags = 0 };
	int error, level = ++depth;

	printf("F stack handler %d on %d uc-flags %#x uc-size %lu uc-sp %d top-distance %ld\n", level,
	    at_entry[0] >= (uintptr_t)alternate && at_entry[0] < (uintptr_t)alternate + sizeof(alternate),
	    uc->uc_stack.ss_flags, N(uc->uc_stack.ss_size), uc->uc_stack.ss_sp == alternate,
	    level == 1 && at_entry[0] >= (uintptr_t)alternate && at_entry[0] < (uintptr_t)alternate + sizeof(alternate) ?
	    (long)((uintptr_t)alternate + sizeof(alternate) - at_entry[0]) : 0L);
	error = sigaltstack(NULL, &old) == 0 ? 0 : errno;
	stack_report("inside", error, &old);
	error = sigaltstack(&new, &old) == 0 ? 0 : errno;
	printf("F stack change-inside error %d\n", error);
#if defined(__x86_64__)
	printf("F stack mc-onstack %ld\n", (long)uc->uc_mcontext.mc_onstack);
#endif
	if (level == 1) {
		first_entry = at_entry[0];
		raise_at(sig);
		printf("F stack nested below %d\n", at_entry[0] < first_entry);
	}
	depth--;
}

static void
stack_test(void)
{
	stack_t new, old;
	int error;

#define	SET(what, pointer, length, bits) do {						\
	new.ss_sp = (pointer); new.ss_size = (length); new.ss_flags = (bits);	\
	memset(&old, 0x7f, sizeof(old));						\
	error = sigaltstack(&new, &old) == 0 ? 0 : errno;				\
	if (error == 0) stack_report(what, error, &old);				\
	else printf("F stack %s error %d\n", what, error);				\
} while (0)

	printf("F stack minimum %lu\n", N(MINSIGSTKSZ));
	SET("small", alternate, MINSIGSTKSZ - 1, 0);
	SET("onstack-flag", alternate, sizeof(alternate), SS_ONSTACK);
	SET("autodisarm", alternate, sizeof(alternate), (int)0x80000000);
	SET("set", alternate, sizeof(alternate), 0);
	catch(SIGUSR1, on_alternate, SA_ONSTACK | SA_NODEFER, NULL);
	raise_at(SIGUSR1);
	SET("disable", NULL, 0, SS_DISABLE);
	error = sigaltstack(NULL, &old) == 0 ? 0 : errno;
	stack_report("disabled", error, &old);
	raise_at(SIGUSR1);
}

/* The signals of faults. */
static sigjmp_buf back;
static uintptr_t fault_at;
static const char *fault_name;

static void
faulted(int sig, siginfo_t *info, void *context)
{
	ucontext_t *uc = context;
	uintptr_t pc, address = (uintptr_t)info->si_addr;

#if defined(__x86_64__)
	pc = uc->uc_mcontext.mc_rip;
	printf("F fault %s sig %d code %d trapno %d addr-data %d addr-pc %d mc-trapno %d mc-err %#lx mc-addr %d\n",
	    fault_name, sig, info->si_code, info->si_trapno, address == fault_at, address == pc,
	    uc->uc_mcontext.mc_trapno, N(uc->uc_mcontext.mc_err), uc->uc_mcontext.mc_addr == fault_at);
#elif defined(__aarch64__)
	pc = uc->uc_mcontext.mc_gpregs.gp_elr;
	printf("F fault %s sig %d code %d trapno %d addr-data %d addr-pc %d flags %#x\n", fault_name, sig,
	    info->si_code, info->si_trapno, address == fault_at, address == pc, uc->uc_mcontext.mc_flags);
#elif defined(__riscv)
	pc = uc->uc_mcontext.mc_gpregs.gp_sepc;
	printf("F fault %s sig %d code %d trapno %d addr-data %d addr-pc %d\n", fault_name, sig, info->si_code,
	    info->si_trapno, address == fault_at, address == pc);
#endif
	siglongjmp(back, 1);
}

#define	FAULT(name, data, code) do {		\
	fault_name = name;			\
	fault_at = (uintptr_t)(data);		\
	if (sigsetjmp(back, 1) == 0) {		\
		code;				\
		printf("F fault %s none\n", name); \
	}					\
} while (0)

static void
fault_test(void)
{
	static const int signals[] = { SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE };
	char *read_only = mmap(NULL, 4096, PROT_READ, MAP_ANON | MAP_PRIVATE, -1, 0);
	char *beyond;
	volatile char byte;
	int file;

	for (size_t i = 0; i < nitems(signals); i++)
		catch(signals[i], faulted, 0, NULL);
	file = open("/mnt/empty", O_RDWR | O_CREAT, 0600);
	beyond = mmap(NULL, 4096, PROT_READ, MAP_SHARED, file, 0);
	FAULT("null", 16, byte = *(volatile char *)16);
	FAULT("read-only", read_only + 8, *(volatile char *)(read_only + 8) = 1);
	FAULT("beyond-end", beyond + 8, byte = *(volatile char *)(beyond + 8));
	FAULT("kernel", 0xffffffc000000000UL, byte = *(volatile char *)0xffffffc000000000UL);
#if defined(__x86_64__)
	FAULT("illegal", 0, __asm__ volatile("ud2"));
	FAULT("breakpoint", 0, __asm__ volatile("int3"));
	FAULT("privileged", 0, __asm__ volatile("cli"));
	FAULT("non-canonical", 0, byte = *(volatile char *)0x8000000000000000UL);
	FAULT("divide", 0, __asm__ volatile("xorl %%edx, %%edx\n\tmovl $1, %%eax\n\txorl %%ecx, %%ecx\n\tdivl %%ecx" :::
	    "eax", "ecx", "edx"));
	{
		uint32_t mxcsr = 0x1d80;	/* divide by zero unmasked */
		uint16_t control = 0x37b;

		FAULT("sse-divide", 0, __asm__ volatile("ldmxcsr %0\n\tpxor %%xmm1, %%xmm1\n\t"
		    "movl $1, %%eax\n\tcvtsi2sd %%eax, %%xmm0\n\tdivsd %%xmm1, %%xmm0" :: "m"(mxcsr) :
		    "eax", "xmm0", "xmm1"));
		FAULT("x87-divide", 0, __asm__ volatile("fninit\n\tfldcw %0\n\tfld1\n\tfldz\n\t"
		    "fdivrp %%st, %%st(1)\n\tfwait" :: "m"(control)));
		__asm__ volatile("fninit");
		mxcsr = 0x1f80;
		__asm__ volatile("ldmxcsr %0" :: "m"(mxcsr));
	}
#elif defined(__aarch64__)
	FAULT("illegal", 0, __asm__ volatile("udf #0"));
	FAULT("breakpoint", 0, __asm__ volatile("brk #0"));
	FAULT("privileged", 0, __asm__ volatile("mrs x9, sctlr_el1" ::: "x9"));
	FAULT("stack-alignment", 0, __asm__ volatile("mov x9, sp\n\tsub sp, sp, #8\n\tldr x10, [sp]\n\tmov sp, x9" :::
	    "x9", "x10"));
#elif defined(__riscv)
	FAULT("illegal", 0, __asm__ volatile(".4byte 0"));
	FAULT("breakpoint", 0, __asm__ volatile("ebreak"));
	FAULT("privileged", 0, __asm__ volatile("csrr t1, sstatus" ::: "t1"));
#endif
	(void)byte;
}

/* How a child ends: what a parent sees. */
static void
child(const char *name, void (*run)(void))
{
	int status = 0;
	pid_t pid;

	fflush(stdout);
	pid = fork();
	if (pid == 0) {
		struct rlimit { long a, b; } none = { 0, 0 };

		syscall(SYS_setrlimit, 4 /* RLIMIT_CORE */, &none);
		run();
		fflush(stdout);
		_exit(0);
	}
	waitpid(pid, &status, 0);
	printf("F child %s signal %d exit %d\n", name, WIFSIGNALED(status) ? WTERMSIG(status) : 0,
	    WIFEXITED(status) ? WEXITSTATUS(status) : -1);
}

static void
nothing(int sig, siginfo_t *info, void *context)
{

	depth++;
}

static void
blocked_fault(void)
{
	sigset_t mask;

	catch(SIGSEGV, nothing, 0, NULL);
	sigemptyset(&mask);
	sigaddset(&mask, SIGSEGV);
	sigprocmask(SIG_BLOCK, &mask, NULL);
	*(volatile char *)16 = 1;
}

static void
ignored_fault(void)
{

	signal(SIGSEGV, SIG_IGN);
	*(volatile char *)16 = 1;
}

/* The frame has nowhere to go. */
static void
no_stack(void)
{

	catch(SIGUSR1, nothing, 0, NULL);
	catch(SIGILL, nothing, 0, NULL);
	signal(SIGILL, SIG_IGN);
#if defined(__x86_64__)
	__asm__ volatile("movq $4096, %%rsp\n\tsyscall" : : "a"((long)SYS_kill), "D"((long)getpid()),
	    "S"((long)SIGUSR1) : "rcx", "r11", "memory");
#elif defined(__aarch64__)
	register long x0 __asm__("x0") = getpid();
	register long x1 __asm__("x1") = SIGUSR1;
	register long x8 __asm__("x8") = SYS_kill;

	__asm__ volatile("mov x9, #4096\n\tmov sp, x9\n\tsvc #0" : : "r"(x0), "r"(x1), "r"(x8) : "x9", "memory");
#elif defined(__riscv)
	register long a0 __asm__("a0") = getpid();
	register long a1 __asm__("a1") = SIGUSR1;
	register long t0 __asm__("t0") = SYS_kill;

	__asm__ volatile("li sp, 4096\n\tecall" : : "r"(a0), "r"(a1), "r"(t0) : "memory");
#endif
}

/* sigreturn of a context that was changed. It returns only when it refuses. */
static void
forge(const char *name, ucontext_t *context)
{
	long result;

	errno = 0;
	result = syscall(SYS_sigreturn, context);
	printf("F forged %s result %ld errno %d\n", name, result, errno);
}

static volatile int bus_count;

static void
bus(int sig, siginfo_t *info, void *context)
{

	printf("F forged signal %d code %d trapno %d\n", sig, info->si_code, info->si_trapno);
	bus_count++;
}

static void
forged_test(void)
{
	static ucontext_t uc;

	catch(SIGUSR1, layout, 0, NULL);
	catch(SIGBUS, bus, 0, NULL);
	printf("F forged null\n");
	forge("unreadable", NULL);
#define	FORGED(name, change) do {			\
	memcpy(&uc, &kept, sizeof(uc));			\
	change;						\
	forge(name, &uc);				\
} while (0)
#if defined(__x86_64__)
	FORGED("mc-flags", uc.uc_mcontext.mc_flags |= 0x100);
	FORGED("iopl", uc.uc_mcontext.mc_rflags |= 0x3000);
	FORGED("interrupts", uc.uc_mcontext.mc_rflags &= ~0x200L);
	FORGED("cs-wide", uc.uc_mcontext.mc_cs = 0x10043);
	FORGED("ss-wide", uc.uc_mcontext.mc_ss = 0x1003b);
	FORGED("cs-kernel", uc.uc_mcontext.mc_cs = 0x20);
	FORGED("xfpu-long", uc.uc_mcontext.mc_xfpustate_len = 1 << 20);
	FORGED("xfpu-short", uc.uc_mcontext.mc_xfpustate_len = 8);
	FORGED("xfpu-gone", uc.uc_mcontext.mc_xfpustate = 16);
	FORGED("fpformat", uc.uc_mcontext.mc_fpformat = 7);
	FORGED("ownedfp", uc.uc_mcontext.mc_ownedfp = 7);
#elif defined(__aarch64__)
	FORGED("el1", uc.uc_mcontext.mc_gpregs.gp_spsr |= 5);
	FORGED("aarch32", uc.uc_mcontext.mc_gpregs.gp_spsr |= 0x10);
	FORGED("daif", uc.uc_mcontext.mc_gpregs.gp_spsr |= 0x80);
#elif defined(__riscv)
	FORGED("spp", uc.uc_mcontext.mc_gpregs.gp_sstatus |= 0x100);
	FORGED("sum", uc.uc_mcontext.mc_gpregs.gp_sstatus |= 1UL << 18);
	FORGED("sie", uc.uc_mcontext.mc_gpregs.gp_sstatus ^= 2);
#endif
	printf("F forged bus %d\n", bus_count);
}

/* sigfastblock. libthr is not linked, so the word is ours. */
static volatile uint32_t word;

static int
fastblock(int command, volatile uint32_t *pointer)
{

	return (syscall(SYS_sigfastblock, command, pointer) == 0 ? 0 : errno);
}

static void
fast_fault(void)
{

	catch(SIGSEGV, nothing, 0, NULL);
	fastblock(SIGFASTBLOCK_SETPTR, &word);
	word = SIGFASTBLOCK_INC;
	*(volatile char *)16 = 1;
}

/* One handler for both: the handlers of a catch() are all the last one's. */
static void
bad_word(int sig, siginfo_t *info, void *context)
{

	printf("F fast bad-word sig %d code %d addr-word %d\n", sig, sig == SIGSEGV ? info->si_code : 0,
	    sig == SIGSEGV && (uintptr_t)info->si_addr == fault_at);
}

static void
fast_bad_word(void)
{
	char *page = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);

	catch(SIGSEGV, bad_word, 0, NULL);
	catch(SIGUSR1, bad_word, 0, NULL);
	fastblock(SIGFASTBLOCK_SETPTR, (uint32_t *)page);
	munmap(page, 4096);
	fault_at = (uintptr_t)page;
	raise_at(SIGUSR1);
	printf("F fast bad-word then unblock %d\n", fastblock(SIGFASTBLOCK_UNBLOCK, NULL));
}

static void
fast_test(void)
{

	catch(SIGUSR1, nothing, 0, NULL);
	printf("F fast unblock-none %d unset-none %d command %d\n", fastblock(SIGFASTBLOCK_UNBLOCK, NULL),
	    fastblock(SIGFASTBLOCK_UNSETPTR, NULL), fastblock(9, NULL));
	printf("F fast unaligned %d\n", fastblock(SIGFASTBLOCK_SETPTR, (volatile uint32_t *)((char *)&word + 1)));
	printf("F fast set %d again %d\n", fastblock(SIGFASTBLOCK_SETPTR, &word), fastblock(SIGFASTBLOCK_SETPTR, &word));
	depth = 0;
	word = SIGFASTBLOCK_INC;
	raise_at(SIGUSR1);
	printf("F fast held delivered %d word %#x\n", depth, word);
	printf("F fast unblock-counting %d unset-counting %d\n", fastblock(SIGFASTBLOCK_UNBLOCK, NULL),
	    fastblock(SIGFASTBLOCK_UNSETPTR, NULL));
	word -= SIGFASTBLOCK_INC;
	printf("F fast released delivered %d word %#x\n", depth, word);
	printf("F fast unblock %d\n", fastblock(SIGFASTBLOCK_UNBLOCK, NULL));
	printf("F fast unblocked delivered %d word %#x\n", depth, word);
	printf("F fast unset %d\n", fastblock(SIGFASTBLOCK_UNSETPTR, NULL));
	child("fast-fault", fast_fault);
	child("fast-bad-word", fast_bad_word);
}

int
main(void)
{

	setvbuf(stdout, NULL, _IOLBF, 0);
	catch(SIGUSR1, layout, 0, NULL);
	raise_at(SIGUSR1);
	floating_test();
	nested_test();
	stack_test();
	fault_test();
	child("blocked-fault", blocked_fault);
	child("ignored-fault", ignored_fault);
	child("no-stack", no_stack);
	forged_test();
	fast_test();
	printf("F end\n");
	return (0);
}
