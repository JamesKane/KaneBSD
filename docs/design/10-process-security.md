# 10 Processes and security

**Purpose.** Provide processes, threads, signals, credentials and the security models that FreeBSD's userland relies on: jails, Capsicum, the MAC framework, audit and resource limits.

## What it replaces

FreeBSD's `struct proc` and `struct thread` are large records guarded by several locks, with state in flag words (`p_flag`, `p_flag2`, `td_flags`, `td_pflags`) whose valid combinations are known to the code that sets them. The process tree, process groups and sessions are guarded by global locks. Security decisions are checks placed by hand at each entry: a privilege check, a jail check, a MAC hook, a Capsicum rights check, an audit record.

Everything userland can observe about these is contract, and is kept. What changes is that the state is typed and the checks are structural.

## Processes and threads

```swift
// [kernel] sketch
enum ProcessStage {                          // being stopped or traced stands beside it, not in it
    case making                              // by fork
    case alive
    case exiting                             // one thread is left, taking it apart
    case zombie(status: ExitStatus, usage: ResourceUsage)
    case gone                                // collected
}

enum ThreadState {
    case runnable(on: RunQueueId)
    case running(cpu: CpuId)
    case sleeping(on: WaitChannel, reason: WaitReason, interruptible: Bool)
    case blocked(on: LockId)                 // waiting for a lock, with priority lent to its holder
    case suspended(SuspendReason)
    case exited
}
```

A zombie has an exit status and no address space, because the case has no field for one. `ps` and `procstat` show FreeBSD's state letters and wait messages, rendered from these ([13](13-contract.md)).

| Topic | Kept from FreeBSD (contract) | Ours |
|---|---|---|
| Creation | `fork`, `vfork`, `rfork`, `pdfork`, `posix_spawn` through libc, `thr_new` | Fork is a transaction: it either completes or leaves nothing behind |
| Identity | PIDs, process groups, sessions, controlling terminals, reaper processes (`procctl`) | One spin lock for the tree, held for a few links at a time. Per subtree was the first plan. A process, its debugger, reaper, group and parent can be in four of them ([`process-lifecycle`](../lld/process-lifecycle.md)) |
| Exit and wait | `wait6`, process descriptors, `SIGCHLD`, reparenting to the reaper | Exit is the gate-and-drain ending of [07](07-lifetimes.md), applied to a process |
| Threads | `thr_*`, `umtx` operations that libthr is built on, thread names, per-thread CPU sets | `umtx` queues are keyed and typed, and robust lists are parsed at the edge |
| Debugging | `ptrace`, `procfs` where still used, `ktrace`, core dumps in FreeBSD's ELF note format | Tracing hooks are designed in at the syscall boundary ([13](13-contract.md)) |
| Executables | ELF64, the auxiliary vector, the shared page, interpreters, `#!`, `execve` and `fexecve` | The image is parsed by the **lib** ELF parser, which is fuzzed |

### Signals

Delivery rules are intricate and all contract: masks, pending sets for the process and for each thread, default actions, `sigaction` flags, queued `siginfo`, alternate stacks, restart of interrupted system calls, stop and continue, and delivery to threads in `sigwait`. The signal frame on each ISA is FreeBSD's layout, from its headers ([02](02-arch-boot.md)).

The implementation is a **lib** state machine, tested on the host against a table of cases recorded from the stock kernel ([14](14-verification.md)).

## Credentials and privilege

A credential (`ucred`) is immutable once made and shared by count. It holds user and group identities, the jail, the MAC label, the login class and the audit identity.

FreeBSD asks "may this credential do this?" through `priv_check`, with a few hundred named privileges, modified by the jail and by MAC policies. We keep the privilege names, because jail parameters and MAC policies refer to them, and make the decision one function:

```swift
// [kernel] sketch
func authorize(_ action: Action, by credential: borrowing Credential,
               on object: borrowing ObjectLabel) throws(Errno) -> Authorized<Action>
```

`Authorized<Action>` is a token. An operation that needs authorisation takes the token as a parameter, so a path that skips the check does not compile. The function consults, in order: the base rule, the jail, the MAC policies, and then emits the audit record. That order is stock's, and is tested against it.

## Jails

A jail is a subtree of processes with its own view: a filesystem root, a hostname, addresses or a whole virtual network stack, and a set of allowed operations. Jails nest. `jail(8)`, `jls`, `jexec` and the `jail_set` and `jail_get` calls, with their parameter names, are contract.

- A jail is a node in one tree, with parameters as typed values. Parameters that modules add (for filesystems, for System V IPC) are declared with a type.
- Removing a jail is an ending ([07](07-lifetimes.md)): close the gate, signal the processes, drain, release what it held.
- Visibility ("can this process see that one, that socket, that mount") is one function of two credentials, used by every projection in L6. A projection that forgets to filter cannot be written, because the unfiltered iterator is not exported.

## Capsicum

Capsicum gives a process capability mode, in which it can name nothing global, and descriptors that carry rights limiting what may be done through them. Much of FreeBSD's base system depends on it.

This fits typed design well:

- A descriptor lookup takes the rights the operation needs and returns a reference typed by them. Using a descriptor without stating rights does not compile.
- Capability mode is a property of the credential-like process state, and the syscall table marks each call as allowed, refused, or allowed with restrictions. The table is generated from FreeBSD's own: `syscalls.master` marks 295 calls as allowed in capability mode. So the two cannot drift.
- `ioctl` and `fcntl` limits on a descriptor are checked in the same lookup.

## MAC framework

FreeBSD's MAC framework lets policy modules (`mac_bsdextended`, `mac_portacl`, `mac_seeotheruids`, and others) hook several hundred decision points and attach labels to objects. `GENERIC` includes the framework, and policies load as modules.

- The decision points are the `authorize` call above. A policy is a method table ([01](01-types.md)), registered through the module system ([15](15-modules.md)).
- The policies shipped with FreeBSD that base-system configuration uses are provided as native modules under their names. Others are listed as absent.
- Labels are stored with the object, in a slot for each registered policy.

## Audit

`GENERIC` includes audit. Records are in the BSM format that `praudit` and `auditd` read, and `auditon` and the audit pipe device control them. Each system call's audit event number comes from `syscalls.master`, so the generator of [13](13-contract.md) emits it. A record is built from the typed, decoded call, after the decision, in one place.

## Resource limits and accounting

`setrlimit`, login classes, `rctl` rules and `racct` accounting, process accounting, and CPU-time and memory statistics. Limits are enforced where the resource is granted, by the same typed call that grants it, so a new resource cannot be added without its limit.

## Terminals

The terminal layer (line disciplines, pseudo-terminals, job control, the console) belongs here because job control ties it to sessions and signals. `termios` behaviour is tested against stock character by character.

## Open questions

- How many of the MAC policies does a default installation, and the common hardening guides, actually load?
- `procfs` is optional on FreeBSD. Is anything in base still unable to do without it?
- Core dump compatibility with `lldb` and `gdb` needs the notes to be exact. How is that tested?
- A virtual network stack for each jail is a large feature ([12](12-network.md)). Does the first jail milestone include it?
