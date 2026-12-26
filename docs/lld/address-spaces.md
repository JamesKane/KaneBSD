# LLD: `address-spaces`

*Accepted by the owner on 2026-12-24, with every recommendation at its end. Not built yet.* M2. High-level design: [06 Memory](../design/06-memory.md). It builds on [`kernel-memory`](kernel-memory.md) and [`threads`](threads.md). Its sisters are [`syscall-path`](syscall-path.md), [`process-lifecycle`](process-lifecycle.md) and [`vnode-layer`](vnode-layer.md).

**Purpose.** What a program sees as its memory: the map, the objects behind it, faults, copy-on-write, `mmap` and its relatives. With one owner for each page, and a reason why each race ends well.

## The hard races, and what decides them

| Race | FreeBSD | Here |
|---|---|---|
| A fault, and an unmap of the same range | The map's lock, a timestamp, and looking again | **The map's lock, held shared for the whole fault.** A fault that must wait gives everything back and begins again |
| Two faults for the same page | A busy flag in the page | **A claim** in the slot of the top object |
| A fault, and a fork | The map's lock | The same: fork holds the parent's map exclusively |
| A copy is made while another CPU still reads the old page through its TLB | `pmap` flushes when it replaces an entry | **Clear, shoot down, then enter** |
| Others see an object, and one copies a page into it | `pmap_remove_all` of the old page, and the lower page stays busy | Remove the old page's mappings, and **a second look** by whoever enters a page from below |
| A chain gets shorter while someone walks it | Object locks and a paging count | **The backing's count of uses**, looked at under both locks |

## The parts

```text
 AddressSpace ── entries, by address ──► MemoryObject ──backing──► MemoryObject ──► …
      │                                    slots: page number → frame
      └── page tables: a cache of the above, never the truth
```

```swift
// [kernel] sketch, core/mem
public struct AddressSpace: ~Copyable, Used {
    let map: SharedLock<EntryMap>
    let root: Ref<SpaceRoot>
}
struct SpaceRoot: ~Copyable, Counted {              // outlives the space while somebody removes mappings
    let user: UserRoot                              // the root's address and the CPUs that use it: all that `core/exec` knows
    let tables: SpinLock<ProgramTables>             // rank `spaceTables`. It says whether the space has ended
}
struct Entry {                                      // inside EntryMap
    var range: PageRange
    var object: Use<MemoryObject>?                  // nil: anonymous, and nobody has touched it. Or a guard
    var offset: UInt64
    var protection, maximum: Protection
    var inheritance: Inheritance                    // share, copy, none, zero
    var needsCopy: Bool                             // the object is seen by others: a shadow before the first write
    var kind: Kind                                  // private, shared, guard, stackGap(guard:), stack
}
public struct MemoryObject: ~Copyable, Used {       // an entry or a shadow has a Use; a file's node has a Ref
    let state: SpinLock<ObjectState>                // rank `memoryObject`, with a wait list, `changed`
}
struct ObjectState: ~Copyable {
    var slots: PageIndex                            // a radix tree, 64 slots to a node
    var pages: UInt64                               // its size
    var kind: Kind                                  // anonymous, file(owner), physical
    var backing: Use<MemoryObject>?, offset: UInt64 // what it is a shadow of
    var soleView: Bool                              // no page of it can be seen through two references
}
```

**A slot** is one word: *empty*, *claimed*, *resident* with a frame and a count of readers, or *leaving*.

- **A claim** on an empty slot means: one thread decides what this slot will be. It is held **until the page is in the page table**, also when the page comes from below and the slot stays empty.
- **A reader** keeps a resident page as it is, while it is copied from or entered into a page table. Many readers do not wait for each other, so all processes can fault the same page of `sh` at once.
- ***Leaving*** is the claim on a resident slot. New readers wait. Those that are there finish soon, since a reader waits for nothing but other CPUs.
- **Who holds a claim never waits for a vnode.** So a filesystem may wait for a claim while it holds one. That stays true for disks in M3: there the filesystem claims the slots itself, under the vnode's lock, and an end of a transfer needs no lock.
- **To wait**: take a `Use` of the object, give everything else back, look at the slot again under the object's lock, and sleep on `changed` if it is still not free. Then begin the fault again.
- **`soleView`** is stock's `OBJ_ONEMAPPING`, and **always false for a file's or physical object**, whose node or device sees it as well. A second reference clears it: a fork, a shadow, a second mapping. Splitting an entry does not, since the parts show different pages. **Only step 2 of a fault sets it again**: with the map held exclusively, under the object's lock, and if the object's one use is this entry. Anywhere else a fork could come between the look and the change.

**Taking pages out** of an object, for `munmap` of a part, `MADV_FREE`, and truncating a file: wait for slots that are claimed; mark the slot *leaving*, wait for its readers, [remove its mappings](#mappings-of-a-frame), take the frame out, wake those that wait. A frame with *holds* is freed by the last hold. A file is made shorter first, under the object's lock, and its pages taken out after that. Whoever puts a page into a slot looks at the size again under that lock.

**For the kernel itself**, which `tmpfs` and `execve` need:

```swift
extension MemoryObject {
    func withPage(_ page: UInt64, _ wanted: Wanted, _: inout Sleepable, _ body: (inout MutableRawSpan) -> Void) throws(Errno)   // made if it is missing
    func resize(to pages: UInt64, _: inout Sleepable)
}
extension AddressSpace {            // also one that no CPU has loaded
    func map(_ request: MapRequest, _: inout Sleepable) throws(Errno) -> UInt64
    func write(_ bytes: RawSpan, at: UInt64, _: inout Sleepable) throws(Errno)
}
```

- **`withPage` never waits for memory**: it throws `ENOMEM`, and has let go of its claim. A filesystem then says `lookAgain(first: .memory)`: the [layer](vnode-layer.md#what-a-filesystem-writes) lets go of all but the file's range and its offset's flag, waits, and begins again. From M3 on, memory may come only after a vnode has been written, so nobody may wait for it with one locked. It waits for claims, as above.
- Beyond the end it is an error of the caller, and a panic. Reading a hole makes no page: `withPage` for reading hands out one page of zeros that all share.
- `resize` to the middle of a page is the caller's work: it writes zeros after the end, so that old bytes do not come back when the file grows.

**Frame records grow** from 32 to 48 bytes, 1.2 % of memory: a frame in an object needs its object and page number, a count of *holds* for I/O, and the head of its list of mappings. `kernel-memory` is amended. The new state is `object(holds:)`.

## The map

- **`EntryMap` is lib code** (*built*, in `lib/maps`): an AVL tree by address, where each node also knows the largest gap below it. So finding room is one walk down.
- **No change can fail half-way.** An operation splits at most two entries, so it takes up to three spare nodes before it begins. Without memory for those it throws `ENOMEM` and has changed nothing.
- An entry that a neighbour has taken over is given to the caller apart from those that were cut out: its pages are still mapped, and only its `Use` is to be ended.
- Neighbours that are equal in all fields and continue each other are joined, as `procstat -v` shows on stock.
- **Changes hold the map exclusively**: `mmap`, `munmap`, `mprotect`, `minherit`, fork, growth of the stack, and giving an entry its first object or a shadow.
- **Nothing sleeps for long under it.** What an operation needs from a file (its object, size, permissions) it gets before. What it takes away (objects, frames, page-table records) it ends after.

### Removing a range

1. Exclusively: cut the entries out into a list of their own.
2. Under `tables`: clear the page-table entries, and take each out of its frame's list of mappings.
3. Shoot down the range on the CPUs of this space. Then drop the holds (below).
4. Give the map back.
5. For an object with `soleView` that another entry still names, take the pages of the range out. Then end the uses of the list. This may free thousands of frames, and nobody waits for it. A later `mmap` never extends an old object over the range, as stock sometimes does.

`mprotect` is the same without 1 and 5: what takes a right away changes the entries (all rights: clears them, with holds), shoots down, and only then gives the map back. What adds one changes the entry only, and the next fault does the rest.

**Until the shoot-down is over, the frames must stay.** The slot does not see to that: another process could truncate the file meanwhile, find no mapping, and free a frame that a CPU of ours still writes to. So whoever clears an entry **first** takes a *hold* on its frame, then takes the record out of the frame's list, and leaves the frame's number in the invalid entry. Holds are counted in the frame's record, under its list's lock. Who wants to free a frame looks there, under that lock, for an empty list and no hold; if there is a hold, it marks the frame, and the last hold frees it. After the shoot-down a second pass drops the holds and clears the rest. That needs no memory, and one shoot-down for the whole range. `mprotect` and the end of a fork's write protection keep their entries, and need no hold.

Step 3 comes before 4, so that no other thread finds the range free while an old translation still works. Frames are given back only in step 5.

## A fault

The handler has a `Sleepable` and holds nothing. `address`, `wanted`, and *from the program or from a copy*.

| # | Step | If it does not work out |
|---|---|---|
| 1 | Hold the map shared. Find the entry, check the protection | No entry: grow the stack if it is a stack gap (exclusive, begin again), else refuse. Refused: `SIGSEGV` or `SIGBUS` as stock on that ISA, or `EFAULT` for a copy |
| 2 | It is a write and `needsCopy`, or the entry has no object | Give the map back, take it exclusively, look again. Make the object; or, if it is **anonymous** and this entry is its one use, only clear `needsCopy` and set `soleView`; or make the shadow. Begin again |
| 3 | In the top object: the slot is resident → become a reader, go to 7. Empty → claim it | Claimed or leaving: wait, begin again |
| 4 | Walk the chain. Under each object's lock: resident → become a reader there. Empty → take a `Use` of its backing, release, go on | Claimed or leaving: wait, begin again. End of the chain: a zeroed frame. If the last object is a file's: outside the file, or the file is dead: **refuse**, `SIGBUS`. Inside: the frame goes into **that** object, whose slot is claimed as well, without waiting for it |
| 5 | **Read, and the page is in a backing object**: it will be entered read-only from there. The claimed slot stays empty | |
| 6 | **Write, or a zeroed page**: take a frame and copy, with no spin lock. [Replace the old page](#replacing-a-page). Put the new frame into the claimed slot | |
| 7 | Enter it into the page table, with claim and reader still held. If it came from below, in two steps: put its record into the frame's list, with an entry that is **not valid yet**; **look again** at each slot above it; then make the entry valid | A slot above is no longer empty, or somebody has removed the record: take out what is left of it, begin again |
| 8 | Give back claim, reader, the map | |

- **The map is held shared from 1 to 8**, so the entry cannot change. This is simpler than stock's timestamps, and it is possible because of the rule: **whoever must wait for a claim, for memory or for a disk holds nothing while it does.** Then a writer for the map waits only for work that a CPU is doing.
- **A fault keeps a `Use` of every object that it has passed**, down to the one where it reads or claims, until step 8. So none of them has one use only, and no collapse can take one away between the two looks. *Collapse* relies on the same: who reads or claims in an object has a `Use` of it.
- **Why the second look**: a shadow over a shared object over an old one. One process claims the page in the middle, and removes the mappings of the old page at the bottom. Another, which had seen the middle empty before, enters the old page after that. Its second look finds the claim. If it does not, its record was there before the claim, and so before the removal, which takes it out. **The entry is made valid only after the look**: otherwise another thread of the program could read the old page through it for a moment, after the writer has written the new one. (The first design had it valid at once. Found while the page tables were built.)
- **A page is entered writable only at a write fault.** So a read never opens a page that has still to be copied, and *dirty* means written. The entry is made with *accessed*, and with *dirty* if it is writable. Hardware never has to set either, and the three ISAs behave alike. A page that is read first and then written costs one fault more than on stock.
- **The entry may be right already**, for this frame and with as many rights or more: another thread was first, or the CPU remembers an old one. All three can remember fewer rights than there are now, and riscv64 also that there was no entry. Drop what this CPU has cached for the page, and return. Never take rights away here.
- **Executable pages**: on arm64 and riscv64 the instruction cache is made to agree with memory before the first executable entry of a frame. A bit in the frame's record says that it was done, and a write mapping clears it. Who writes to the frame through the direct map, such as `execve`, a debugger or a read from a disk, clears it too: that comes with *Faults and fork*. QEMU does not show it when this is missing.
- Neighbours are not entered with a page, as stock does for reads. Without a claim on each it would break the rules above, and with claims it needs measuring: M6.
- *Built*: nothing says when memory comes free, so a fault that waits looks again every 10 ms, and after 30 s asks `OutOfMemory`, which L5 has to supply. Until it does, a fault waits for ever.
- *Built*: two threads that enter the same page from below share the entry that is not valid yet. The space counts its removals, and who makes the entry valid does so only if none has happened since. `removeAllMappings` takes out such entries too.
- *Left for later*: who writes into a page that a program has mapped executable already, as a debugger does, must make the instruction cache agree itself. The bit counts only at the next entry.
- **No memory**, whether for a frame, a node, a table page or a mapping record: give all back, wait, begin again. All of it is taken before anything is cleared. After three waits of 10 s, the largest process is killed, by stock's choice and with its message. A process that is ending does not wait: its fault is refused, which nobody can see.
- **For somebody else** (`execve` filling a new space, `hold`, a debugger): steps 1 to 6. The frame is held and nothing is entered.

### Replacing a page

The top object gets its own copy of a page that was seen read-only from below:

1. **In this space**: clear the old entry, shoot down, and only then enter the new one. Otherwise another thread of this program could read the old page after this one has written the new.
2. **If others see the top object** (`soleView` is false), other spaces may show the old page too, also through shadows of it. Then remove *all* mappings of the old frame first. The others fault, wait for the claim, and find the new page. Some of the mappings that go may be good ones, by another chain. Those fault once more.

`soleView` cannot become false meanwhile: for this entry that takes the map exclusively, and if another space had the object, it was false already.

### Mappings of a frame

A frame's list of mappings has one record for each page-table entry that names it: space, address, links. 32 bytes, from a zone. The lists are guarded by 256 locks, by frame number (rank `mappingLists`), after `tables`.

*Remove the mappings of a frame*. New ones may be added at the head of the list meanwhile, by other chains. So the caller notes the length first, and takes at most as many, from the tail:

1. Under the list's lock: take a `Ref` to the `SpaceRoot` of the last record, note its address. Release.
2. Under that space's `tables`: if they are gone, or there is no *valid* entry for this frame, go on: a number left in an invalid one belongs to an `munmap`. The record is looked for in the frame's list, by space and address: as long as the page has sharers, as stock's. Otherwise clear it and take the record out, with the list's lock inside.
3. Shoot down that page in that space, with no lock held. Go on.

**Between 2 and 3 a CPU may still use the page, though the entry is empty and the record gone.** Two others must know that (the first design missed both):

- Who removes the same frame's mappings, and finds none left. So **everybody who empties an entry holds the frame until its shoot-down is over**, under the list's lock, together with the change of the entry. If the frame has a hold at the end, every CPU forgets everything. A hold for I/O causes that too, without need. It is rare: measured in M6.
- Who enters another frame at that page. So each space counts its removals under way, in `tables`. While there are any, `enter` shoots the page down first. `munmap` and `mprotect` always shoot their whole range down, also where they found nothing.

It waits, so it needs a `Sleepable`. No list of spaces has to be kept, and it ends.

## Copy-on-write

Stock's scheme, with its words. A **shadow** is an anonymous object that holds the pages which were changed, and has the original as its backing.

**Fork**, holding the parent's map exclusively, for each entry by its inheritance:

| | |
|---|---|
| `share` | Give it an object if it has none, and **its shadow if it has `needsCopy`**. The child's entry names the same object |
| `copy` | With no object: the child's has none either. Otherwise both entries name the same object, and both get `needsCopy`. The parent's page-table entries lose *write*. As on stock this holds for a `MAP_SHARED` entry too, after `minherit(INHERIT_COPY)`: the parent's own next write goes to a private copy |
| `zero` | The child gets fresh anonymous memory |
| `none`, and gaps | Nothing, or the same gap |

Then **one shoot-down** of the parent, and the map is given back. Not before: a thread of the parent on another CPU could still write to a page that the child is meant to see as it was.

- The child's page table starts empty. Its first faults fill it. Stock copies it; whether that is worth it is measured in M6.
- Memory held for I/O (`HeldPages`) during a fork is as on stock: what the device or the kernel writes goes to the page that was held, which after a write by the program may belong to the child. The manual warns of it.

**Chains get shorter** when an object is the backing of one shadow and of nothing else: its count of uses is 1. A shell that forks in a loop would otherwise build a chain without end. Three things prevent that:

- **No shadow where none is needed**: step 2 of a fault. If the child has gone before the parent writes, the object is the parent's alone again.
- **Collapse, at any depth.** The walk of step 4 tries it at each object whose backing has one use. With forks that overlap, the object at the top always shares its backing with the youngest child, and it is the ones below that must merge.
- **A new shadow looks at the whole chain** (`shortenChain`), and collapses all that can be, with the map held exclusively. A walk alone is not enough, as was found while this was built: it stops where it finds its page. With no more pages written than there are children at once, what became single lay below every walk, and 10,000 forks made a chain of 10,000. A chain grows only by a new shadow, so this bounds it by what others still use. Stock collapses when a use ends instead, for which each object has a list of its shadows.

*Collapse*, of a front and its back:

1. Lock the front, then the back. The back must be anonymous, never a file's, and have one use.
2. Go through at most 64 pages of the back. Outside the front's window, or the front has its own: free it, or leave that to its last hold. The front's slot is empty: move it. The front's slot is claimed: leave it for another time. No memory for a node: stop.
3. If the back is empty, the front's backing becomes the back's own. Not if the back has one and the front sticks out past the back: what reads as zeros there would then show the page behind. Release, and leave the empty back to the ender.

- *Built*, with the steps of a fault on the objects (`PageWalk`), in `core/mem/{Objects,Collapse}.swift`. The checker searches collapse whole, and the models where threads sleep within one or two preemptions.
- A chain that is half collapsed is a valid chain: every page is in the front, or in the back, and never in neither.
- **Why nobody sees a page missing**: a walker takes its `Use` of the backing under the front's lock. If the count is 1 under both locks, there is no walker, no reader and no claim in the back, and none can come.
- Mappings of a moved page stay valid. They belong to the frame. A page that is freed must have none, or it is a panic: the rule for replacing saw to that.
- A walker **drops** its `Use`, after the locks. If it was the last one, the ender ends the object, never the fault, which holds the map.
- **A chain ends in a loop** in `giveBackLast`, not by one `deinit` calling the next: a chain of a thousand would overflow the stack.
- **Bypass**, stock's second way (the front has every page itself, so the back is not needed, though others use it) is left out. A counter shows the longest chain, and a test fails above 8 for a shell that forks 10,000 times, one child after another, and with four that overlap, with few pages and with many.

## The page tables

- One walker, from `kernel-memory`, with the user half's layout. `tables` guards the entries and the table pages. Table pages are freed only when the space ends, when no CPU has it.
- **Which CPUs use a space**: a `CpuSet` in `UserRoot`.

| A CPU gets a thread of this space | Somebody changes the tables |
|---|---|
| 1. Set its bit | 1. Change the entries |
| 2. Load the root and drop what is cached | 2. Load the set |
| | 3. Ask those CPUs |

With a sequentially consistent fence between 1 and 2 on both sides: the argument is the one for a CPU that starts, in [`kernel-memory`](kernel-memory.md#shoot-down). A CPU clears its bit after it has loaded another root and dropped the old one's entries.

- **M2 uses no tags** (PCID, ASID). Each switch to another space drops what is cached for programs. A thread of the kernel runs on the kernel's root, not on the last program's. So a space with no running thread is on no CPU, and can end. Tags are added in M6, where they can be measured, behind `SpaceRoot`.
- *Built* in `arch`: a program's entries, the number that stays in an invalid one (`kept`), a program's root and the way back from it, and the instruction cache. Every valid page can be read, as on stock. On riscv64 `invalidateHere(page:)` drops all that the hart has of programs, since a new entry may have come with a new table: right after a fault, and wrong in a loop over pages.
- **Not shown by any test**, since QEMU forgets more than it must: arm64's barriers and cache maintenance, and riscv64's fence after a new root. They follow the manuals. arm64 reads the cache's line sizes of the CPU it runs on, which is not enough where CPUs differ.
- arm64 needs no set of CPUs, since `tlbi` reaches all. It keeps one for the checks.
- *Built*: `SpaceRoot` with `enter`, `remove`, `clear`, `restrict` and `end`, and `removeMappings`. `UserRoot` has the three ways in which a CPU changes its root, so that the checker runs them.
- `shootDown(range, of: space, &context)` is `kernel-memory`'s protocol, with the space's set instead of all CPUs. The request also names the root, so that a CPU which has moved on does nothing.

**The end of a space**: every thread has left it, so no CPU has it and no shoot-down is needed. Under `tables`, a table page at a time, with the lock let go between: take out the mapping records. A record has no reference to its space, so this comes before the last one goes. Then mark `tables` as ended. `munmap` of a large range works in the same pieces. Then free the table pages, a gigabyte's at a time, and end the entries. Who removes a mapping meanwhile has a `Ref` to the root, and finds the mark.

## Uses

A process's space can be needed by others for a moment: a debugger, `procstat`, a thread of `vfork`. Its end sleeps, so a plain `Ref` will not do: a `deinit` has no context. The same holds for vnodes and open files. One type serves all, in `core/exec`:

```swift
public protocol Used: Counted, ~Copyable {
    var uses: UseCount { borrow }
    static func giveBackLast(_ object: consuming Ref<Self>, _ context: inout Sleepable)
    static func dropLast(_ object: consuming Ref<Self>)         // by default the ender's list. A vnode has its mount's
}
@frozen public struct Use<T: Used & ~Copyable>: ~Copyable {
    public init(new: consuming Ref<T>)                          // the first, which the object is made with
    public init(adding: borrowing Ref<T>, _: inout Spinning)    // for who has found the object, under its lock
    public borrowing func share() -> Use
    public consuming func end(_ context: inout Sleepable)
    deinit                                                      // dropped: a thread, the *ender*, ends it soon
}
```

- **`Use` itself only ever takes the count from 2 or more to one less.** If it holds the last one, `end` calls `giveBackLast`, and the object takes the count to 0 under its own lock, together with whatever else changes then. So nobody who looks under that lock sees an object with no uses and the wrong state. A new use from 0 is made only under that lock, too.
- **Dropping one is allowed.** An error path that throws does it without a word. The last use is then ended by the ender's thread (vnodes have [one of their own](vnode-layer.md#a-vnodes-life)), from a list through the object's own links, so nothing is allocated. That list has a spin lock of rank 38. So a `Use`, like a last `Ref`, is not dropped under a lock of rank 40 or more.
- **The ender hands vnodes on** to theirs, and never waits for a vnode's lock: a filesystem that holds one may be waiting for the memory that the ender is about to free.
- **`giveBackLast` looks at the count again** under the object's lock: somebody may have taken a new use since. Then it only gives one back.
- `finishDropped(&context)`, called *finish* elsewhere, waits until all that was dropped before is ended. Exit and unmount call it, since others see what is still open. It does not wait for vnodes that were handed on to the vnode ender. An ender, and code inside `giveBackLast`, may not call it: a panic.
- Where the time matters to a program, the code calls `end`: a pipe's last writer, say. A counter shows how many were left to the ender.
- *Built* in `core/exec/Use.swift`, and tested with 6 threads on 4 CPUs that share, end and drop. It holds an address and not a `Ref`, because Swift refuses `discard self` on a type with a stored `Ref`.

## What programs ask for

| Call | Notes, each traced or read on stock |
|---|---|
| `mmap` | `MAP_ANON`, `PRIVATE`, `SHARED`, `FIXED`, `EXCL`, `GUARD`, `STACK`, `ALIGNED(n)`, `NOCORE`, `PREFAULT_READ`. `FIXED` replaces what is there, in one step |
| `munmap`, `mprotect` | With `PROT_MAX`. Raising above the maximum is `EACCES` |
| `minherit`, `madvise`, `msync`, `mincore` | `madvise`: `DONTNEED` **keeps the contents**, as on stock, and so does nothing until M3. `FREE` may throw pages away, if the object is anonymous with `soleView`. Other advice is accepted, as stock does |
| `break` | By stock's rules, though nothing in the exit test uses it. amd64 alone has the call. `execve` says where the data segment begins (`setDataSegment`); a program without one gets `ENOMEM` |

*Built*, but for what follows. `mincore` says only whether a page is there (`INCORE`); the other bits come with the page cache (M3). Of `madvise`, only `FREE` does anything. `msync` has nothing to write for `tmpfs`. No mount forbids execution yet, and the flags of an immutable or append-only file are not looked at for a shared mapping: with the filesystems that have them.

- **Files**: a vnode offers a memory object ([`vnode-layer`](vnode-layer.md#a-files-memory)). A private mapping is an entry on that object with `needsCopy`. **As long as an entry or a shadow has a `Use` of the object, the object has a `Use` of its vnode.** `mmap` puts it there, under the object's lock, if there is none. `giveBackLast` takes it out, and ends it after the lock.
- **Stacks grow** into their gap by stock's rules: `RLIMIT_STACK`, `sgrowsiz`, and the guard's pages.
- **Where things go**, and address-space randomisation, follow stock's `elf64` settings. The harness turns randomisation off on both kernels, so that transcripts match.
- **Limits**: `RLIMIT_AS`, `RLIMIT_DATA` and `vm.max_user_wired` where the range is granted. `mlock` returns `ENOMEM` until M3.

## Locks

In the order in which they may be taken. The whole table is in [`threads`](threads.md#lock-order).

| | Lock | Held during |
|---|---|---|
| Sleep | `map` | A fault, shared. A change, exclusive. Two maps only in fork, where nobody else knows the child's |
| Spin 32 | A memory object. Two only front, then back, in collapse | A look, or a batch |
| Spin 34 | `tables` | Changing entries |
| Spin 36 | Lists of mappings | One record |
| Spin 38 | The ender's list | One link |

A shoot-down and a wait happen under `map`, and under none of the others.

## Failures

| Failure | Result |
|---|---|
| No memory in `mmap` or fork | `ENOMEM`; nothing changed. Fork ends the half-made child space |
| No memory in a fault | Above |
| The object cannot supply the page: past the end of the file, a dead vnode, an I/O error | `SIGBUS`, with stock's code |
| A slot, a frame or a mapping in a state that it should not be in | Panic with both |

## Tests

| Where | What |
|---|---|
| Host | `EntryMap` against a plain array of pages, with random operations, and with each allocation failing in turn. `PageIndex`. The rules for placing |
| Host | **The object layer against a model that copies everything at fork**: random maps, forks, writes, unmaps, and each byte compared |
| Checker | The models below |
| Kernel, 4 CPUs | Threads that write, fork, unmap and `mprotect` the same ranges, with patterns that show a page of the wrong age; failing allocations; the count of frames before and after |
| Call tests | Each call of the table, on both kernels |

`MemoryObject`, `Collapse`, `Fault` and the lists of mappings are generic over a world, as `core/exec` is. The host's model and the checker run the kernel's code.

| Model | Planted bugs |
|---|---|
| Fault against unmap | Frames freed before the shoot-down; the map given back between 3 and 7 |
| Two threads, one page: a reader and a write fault | The new entry made before the old is shot down |
| Two processes, one top object | The old page's mappings not removed; removed before the claim |
| **Three levels, the middle one shared and writable** | No second look; `soleView` replaced by counting entries, or set outside the map; `Use`s given back on the way down |
| Two threads, one page from below | The claim given back before the page is entered |
| Taking a page out against readers and a hold | Freed with a hold; a reader let in after *leaving*; an `munmap` in another process without holds |
| Two processes, one missing page of a file, and a truncation | No claim in the file's object; the size not looked at again |
| Fork against a write on another CPU | The shoot-down left out; done after the map is given back |
| Collapse against a walk | The count looked at under one lock; the `Use` taken after the front's lock is released; a page out of the back before it is in the front |
| A switch against a shoot-down | The bit set after the root is loaded; cleared before |

## Jobs

| Job | Files in `core/mem/` | Needs |
|---|---|---|
| Shared, first, by one hand | The types above; the larger frame record; the declarations of `removeMappings`, of the fault's entry point and of `hold` | `syscall-path`'s shared 1 |
| `arch` | A program's protections, with write and execute at once as stock allows; *accessed* and *dirty* in user entries; `invalidateHere(page)`; the instruction cache | Before *Tables* |
| The map | `lib/maps`: `EntryMap`, for values that cannot be copied | |
| Objects | `MemoryObject`, `PageIndex`, `Collapse`, taking pages out | Shared |
| Tables | `ProgramTables`, `SpaceRoot`, `MappingLists`; shoot-down for one space; the root at a switch, as a function that `Switch` calls | Shared; `arch` |
| Faults and fork | `AddressSpace`, `ProgramSpace`, `ProgramMap`, `Fault`, `ForkSpace`, `Hold`; the models but for truncation. *Built* | All above, and `UserMemory` |
| Calls | `contract/syscall/Memory.swift` | Faults |
| Models | By someone who wrote none of it | |

## Left out

- Paging in and out, the page daemon, swap, the cache of file pages: M3's `page-cache`. The fault has its place: after step 4, *the backing is a vnode and has no such page*. It gives everything back, asks the filesystem, and begins again.
- `mlock` and wired limits: M3. Superpages, tags, copying the page table at fork: M6, measured.
- Shared memory by name (`shm_open`, System V): M4.

## What the owner decided

1. **No tags and no superpages in M2.** It is slower and much easier to prove. *Recommended.*
2. **48 bytes for each frame**, 1.2 % of memory (stock's `vm_page` has 104). *Recommended.* The other way is to find mappings by walking from the object to its entries, as Linux does. That needs less memory and a harder lock order.

## What the first review changed

Fable found ten errors and eleven gaps. The largest: a read fault could open a page for writing that had still to be copied; with three objects in a chain, a process could go on seeing an old page, and later a freed one; forks that overlap built a chain without end; a file's object could end while a program still ran from it.

Pages are now entered writable only at a write fault. The second look and `soleView` are new, and so is the way to take a page out of an object. Entries hold a `Use` of their object instead of a `Ref`.

**The review of all four together** found that two processes could each put a page into the same place of a file, and that a page could appear behind a file's new end. It also asked for what `tmpfs` and `execve` need of objects and spaces.

**The second round** found most of this right, and five errors. A private mapping of a file could have written to the file, since the rules for anonymous objects did not say that they were for those only. Truncating a file could free a frame that another process's CPU still reached. `MADV_DONTNEED` lost data. `soleView` could be set at a bad moment. Entering neighbours broke the rule of the claim, and is left out.
