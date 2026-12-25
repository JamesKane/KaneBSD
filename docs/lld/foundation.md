# LLD: `foundation`

*Accepted by the owner and built on 2026-12-24. [What the code changed](#what-the-code-changed) in the draft is at the end.* M0 step 6. High-level design: [01 Type discipline](../design/01-types.md), and [05](../design/05-execution.md#contexts-as-types) for contexts.

**Purpose.** Fix the shapes that all later code is written against: how state is locked, how code proves what it may do, how objects are shared, how an open set of implementations is called, and how errors and text look. Changing one of them later means changing everything.

## What the experiment showed

Run on 2026-12-24 with Swift 6.4.4 and the kernel's flags, on three ISAs at `-Onone` and `-Osize`. The lock, token, `Late` and method-table shapes were also compiled as two modules, as the kernel will use them. The locks were run on the build machine with four threads and four million updates.

| Question | Answer |
|---|---|
| Can a lock hold its value inline, with ordinary Swift? | **No, and nothing warns.** A value stored beside the lock word and changed through a cast pointer compiles. At `-Osize`, on all three ISAs, the function takes the lock, never writes the value, and releases it. The same lock passed the thread test on the build machine, so testing alone would not find this |
| What does work? | Three forms, all correct: raw storage (`@_rawLayout`), storage made of public `Atomic`s, and a pointer to separate memory. The first two compile to the same number of instructions |
| Do borrowed tokens stop code from sleeping under a spin lock? | **No.** The closure can capture the caller's `borrowing Sleepable` and use it. [05](../design/05-execution.md) was wrong on this point |
| What does? | **Tokens passed `inout`.** The lock then holds the token exclusively while the closure runs, and using it inside is a compile error, also through a helper function. A token still costs no instruction |
| How are global locks initialised? | **Lazily, through `swift_once`**, in every form that holds a value. An interrupt that arrives during that first use, and uses the same global, would wait for ever |
| Is there a global that is not lazy? | Yes: one that holds an atomic address, with its initialiser marked `@inline(__always)`. Without that mark the same type is lazy |
| Counted references | A `~Copyable` reference works. Use after a move, and keeping a borrowed one, are compile errors. Reading a field through it is one load |
| Method tables | A table can hold plain Swift functions. They take `Span`s and throw typed errors, nothing is boxed, and a call is one indirect branch. Nothing stops a stored closure from capturing, which allocates |
| `Errno` as an enum or as a struct | Both are returned in registers. The struct saves up to 7 instructions where a raw number is converted, and nothing elsewhere |
| Text | `"nvme\(unit): timeout at \(hex: a)"` compiles with no `String` and no heap, to about 40 instructions |

## The module

One Swift module, `KernelFoundation`, in `foundation/`. On the build machine Swift has a `Foundation` of its own. It is below everything: `arch` imports it. It imports a C header for what needs an instruction: masking interrupts, and the pause in a spin loop. It also builds on the host, where the tests run.

## Locks

```swift
// [kernel] sketch
public struct SpinLock<Value: ~Copyable>: ~Copyable {
    public init(_ value: consuming Value)
    public borrowing func withLock<C: Context & ~Copyable, R: ~Copyable, E: Error>(
        _ context: inout C,
        _ body: (inout Value, inout Spinning) throws(E) -> R) throws(E) -> R
}
```

- The value is reachable only inside `body`, and cannot be moved out of it.
- Interrupts are masked while the lock is held, and restored to what they were. FreeBSD's spin mutexes do the same.
- It is a test-and-test-and-set lock. Fairness is measured in M6, on the first boards, since QEMU says nothing about it, and the interface does not change with it.
- `body` receives a `Spinning` token, with which it can take another spin lock.
- A lock's rank, and the debug check of it, need to know the current CPU. They arrive together in M1, with `threads`.
- Locks that sleep, and shared-exclusive ones, take `inout Sleepable` and lend it to their closure again. They need a scheduler, and belong to `threads` too.

**Where the value lives.** In a `Cell`, which declares raw storage with `@_rawLayout`. Its address is used only inside `withUnsafePointer(to:)`. Swift's own `Atomic` is built on the same attribute. No other type uses it, and when SE-0556's `Cell` ships, this one is replaced.

## Globals

```swift
let processes = Late<SpinLock<ProcessTable>>()     // static: one word, zero
try processes.start(SpinLock(ProcessTable()))
processes.value.withLock(&context) { table, _ in … }
```

- `start` is called once, at a known point of the boot. A second call throws `EBUSY`.
- Use before `start` traps at once, where `swift_once` would have hidden the order or hung.
- Each use costs one load and one branch.
- A global that is a plain number or an `Atomic` needs none of this: it is static already.
- `start` allocates. Until M1 has the kernel's zones, a small fixed area serves those requests.

A build check refuses a global that is made at its first use (`cmake/CheckForbiddenCode.cmake`).

## Contexts

Tokens are zero-sized, `~Copyable`, and **always passed `inout`**.

| Token | Made by | Lends |
|---|---|---|
| `Sleepable` | A thread's entry point and the system call path, with an `@unsafe init` | Itself to a lock that sleeps, `Spinning` to a spin lock, `InEpoch` to a section |
| `Spinning` | A spin lock, for its closure | `Spinning` |
| `InInterrupt` | The interrupt entry, with an `@unsafe init` | `Spinning` |
| `InEpoch`, `Pinned`, `FenceSignal` | With their mechanisms, in later milestones | — |

- Function signatures say what they need: `inout Sleepable` may sleep, `inout some Context` runs anywhere, and no token at all means that it takes no lock.
- **A `deinit` has no token, so nothing that ends by itself can sleep.** An object whose ending must sleep has a `consuming func` that takes `inout Sleepable`, or hands its last part to a work queue. The compiler enforces this too.

## Counted references

```swift
// [kernel] sketch
public protocol Counted: ~Copyable { var references: RefCount { borrow } }
public struct Ref<Object: Counted & ~Copyable>: ~Copyable {
    public init?(_ object: consuming Object)       // nil when there is no memory
    public var object: Object { borrow }
    public borrowing func share() -> Ref           // counts one more
    deinit                                         // counts one less, and the last destroys
}
```

- `RefCount` behaves like `refcount(9)`: 32 bits, and it saturates. An overflow then leaks an object and never frees one in use. A debug build panics.
- Only `Ref` can count down. A lookup table that holds an uncounted address uses `acquireUnlessZero`, as FreeBSD does.
- Two references that point at each other leak, as in C. The design of each object says which direction is counted.

## Method tables

An implementer writes a type that conforms to a protocol. The table is made from the type, in this shape for each interface:

```swift
// [kernel] sketch
public protocol FileType: ~Copyable {
    func read(into: inout MutableSpan<UInt8>, _: inout Sleepable) throws(Errno) -> Int
}
struct FileMethods {
    let read: Method<Use<File>, MutableSpan<UInt8>, Void, Int, Errno>
    init<F: FileType>(_: F.Type) { read = Method { (file, into, _, context) throws(Errno) in try file[bodyAs: F.self].read(into: &into, &context) } }
}
```

- **L5 has no `unsafe`, and the tables and what is behind them are in L5.** So the unsafe steps are below it, once, and checked. *Built*:
  - **`Method`**, `ChangingMethod` and `LookMethod` hold one function without a context, and have its type in theirs. A closure that captures is a panic when the table is made. They take the object, two values that may be `inout`, and the context. A function that needs more gets a structure.
  - **`Erased`** is a value of any type in memory of its own. To use it as another type is a panic.
  - In `core/exec`: **`Body`**, an `Erased` that lives from an object's first use to its last. **`GroupLocked`** and `Held`, an object whose content is an `Erased` under a lock that several objects may share.
- **A type is known by the address of its metadata** (`TypeKey`). Each module may have its own copy of that. So a table is made in the module that has the type. A mistake is a panic, never a wrong type.
- On the build machine a closure in generic code always has a context. So all this is tested at boot (`image/FileTest.swift`).
- A missing method does not compile. Where a method is optional, the protocol has a default that throws the errno FreeBSD would.
- A table is private to its interface, so only that initialiser can put functions in it, and it captures nothing.
- `@convention(c)` functions remain only where C is on the other side: `ckpi`.

## `Errno`

An enum with FreeBSD's names and numbers, `case ENOMEM = 12`. `./kb abi` writes it from `sys/errno.h`, so it is checked like the rest of the contract.

- It is an enum, although a struct is slightly smaller, because 0 is then not an error that can be thrown.
- Names that repeat a number (`EWOULDBLOCK`, `EOPNOTSUPP`) are static constants.
- **The negative ones are left out**: `ERESTART`, `EJUSTRETURN` and the others tell the system call path what to do, and are not errors. They become cases of that path's own result type (`syscall-path`, M2).

## Addresses and flags

- `Address<Space>` with the spaces `Physical`, `KernelVirtual`, `UserVirtual` and `Bus`. Two spaces do not compare, subtract or convert. Adding is checked and returns an optional, except by a distance known when compiling. The ABI's `UserInput` and its relatives stay: they also say in which direction the kernel copies.
- `BitFlags` with `|`, `&` and `contains`, as [01](../design/01-types.md#state-is-a-type) says.

## Text

```swift
log("nvme\(unit): timeout at \(hex: address)")
```

- The line is built in a fixed buffer of 120 bytes on the stack, and then handed on whole, so lines from two CPUs do not mix. A longer line is cut, and ends in `…`.
- Numbers, `hex:`, static text, byte spans and `Errno` can be interpolated. A type of ours adds itself with an extension. Bytes from outside have control characters replaced.
- It replaces the `TextOutput` protocol of [01](../design/01-types.md#text). The early console is one receiver, and the message buffer another.

## Tests

- **Probes** for each fact above that this rests on, the lost write among them. When 6.5 fixes something, a probe says so.
- **Refusals**, one probe each: sleeping under a spin lock, directly and through a helper; keeping a token; making one without `unsafe`; use after a move; keeping a borrowed reference; mixing address spaces.
- **On the host**: the lock and the references under threads, saturation, and each number and text form.
- **In the kernel**, at each boot, on three ISAs: a `Late` lock is started and used, a reference is shared and destroyed once, a method table is called, and interrupts are masked inside a lock and restored after it.

## Steps

1. The module, with `Errno` from the generator, addresses, flags and text. The boot messages move to `log`.
2. Tokens, `Cell`, `SpinLock` and `Late`.
3. `RefCount`, `Ref`, and the method table shape with one example in the tests.
4. The boot test, and the changes to the high-level designs below.

**Done when** (*all of it is, 2026-12-24*) the tests above pass on three ISAs, and putting back the inline value, a borrowed token and a lazy global each fail a probe or the build.

## What the owner decided

1. **`RawLayout` is accepted as a third experimental feature**, for one file of this module. The alternatives need no experimental feature:
   - *Storage made of public `Atomic`s.* The code is as good, but each lock must state its size in words by hand, `SpinLock<Table, 4>`, and a wrong one is found only when it runs.
   - *A pointer to separate memory*, as [01](../design/01-types.md#locks) said before. It costs an allocation for each lock and a load for each use, in every vnode and every socket.
2. **Tokens are passed `inout`** instead of `borrowing`. Without it, the rule against sleeping under a spin lock is not enforced.

## Left out

- Locks that sleep, lock ranks, wait queues and `Pinned` (`threads`, M1). Epochs (M5).
- Collections beyond Swift's own, until something needs one.

## What the code changed

- **The check for lazy globals looks at optimised SIL, not at the linked kernel.** The compiler often inlines `swift_once`, and then the kernel has no symbol of that name. The check leaves out functions of the standard library: every enum with raw values brings the seed of its `Hasher` along, and nothing here hashes with it.
- `LockRank` waits for its checker, so that no lock takes a parameter which nothing reads.
- With a plain value in `Cell`, the lock still passes the test with eight threads on the build machine. It fails the boot test. What depends on the kernel's flags is tested in the kernel.
- `log`, and the memory behind `Late` and `Ref`, are calls up, through three C declarations in `foundation/include/services.h`. `arch` and `image` implement them now, and M1's console and zones later.

**Not tested yet:** that a lock turns interrupts on again, on amd64 and arm64. Before M1 there is nothing there to take one. On riscv64 it is tested.
