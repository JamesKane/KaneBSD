# LLD: `vnode-layer`

*Accepted by the owner on 2026-12-24, with every recommendation at its end. Not built yet.* M2. High-level design: [11 Files and storage](../design/11-storage.md). It builds on [`threads`](threads.md) and [`foundation`](foundation.md). Its sisters are [`syscall-path`](syscall-path.md), [`address-spaces`](address-spaces.md) and [`process-lifecycle`](process-lifecycle.md).

**Purpose.** The interface that every filesystem is written against: vnodes, their locks and their lives, the walk along a path, mounts, open files and descriptors. `devfs` and `tmpfs` use it now, and UFS in M3 must not need it changed. So UFS was read first.

## What UFS needs

Read in `sys/ufs`, and answered here:

| UFS | Here |
|---|---|
| A lookup leaves behind where in the directory it found the name, or room for a new one. `create`, `remove` and `rename` use it later, and it is good only while the directory stays locked | `find` returns a **`Place`**, under the exclusive lock. The change takes it, under the same lock |
| With soft updates, an operation may have to let go of its locks, do some work without them (write one file out, or the whole mount), and then says `ERELOOKUP`: do it all again | `throw .lookAgain(first: work)`. The layer lets go of everything, calls `beforeRetry(work)`, and begins again |
| `rename` locks up to four vnodes, tries without waiting, lets go and restarts. It walks up from the target to see that a directory does not move below itself | **The layer locks all**, in one order, with one lock for each mount's renames. The filesystem gets them locked |
| Finding a vnode by inode number, `ffs_vget`: two threads may both make one, and one of them loses. A new file's vnode is written to while nobody else can find it | The table of a mount has the state *making*. The filesystem itself asks for vnodes and makes them, and has the new one locked |
| Soft updates and `sync` go through a mount's vnodes, and take locks **out of order, without waiting** | `tryExclusive`, and a walk over the mount's vnodes |
| `ufs_inactive` writes to disk, when the last user goes, for half a dozen reasons. It may ask that the vnode be thrown away, since the inode is free now. It may need the write section, and is put off if it cannot have it (`VI_OWEINACT`) | `needsLastUse`, and `lastUse`, which says *keep* or *reclaim*, or `lookAgain`. What cannot be done now is put off to a thread |
| After `create` or `rename` it shortens or writes the directory, with the child unlocked (`ffs_vput_pair`) | `settle(directory)` |
| Snapshots, unmounting and remounting read-only stop all writers of a mount. Some are let through, since others wait for them (*secondary writes*), and so is the one who stops them | A **write section** for each mount, with two classes and an owner |
| All snapshots of a mount share one lock, which their owner takes again | **The lock stands beside the node**, and can be shared |
| A block's place on the disk, for the page cache | `map(offset)`: M3's `page-cache` |

## What the experiment showed

Compiled on 2026-12-24 with Swift 6.4.4 and the kernel's flags, on three ISAs, at `-Onone` and `-Osize`.

| Question | Answer |
|---|---|
| Can a filesystem's functions, typed by its own node, become one table without types? | Yes, with a detour. A `@convention(thin)` function made in generic code is refused (*nontrivial thin function reference*). So closures that capture nothing are stored in a structure, and their code words are taken out, after a check that the other word is 0. `Thread` does so already. It is one `unsafe` function, for all tables |
| Can a locked vnode be a value that cannot be kept? | Yes: `~Escapable`, tied to the vnode. An attempt to store one does not compile |
| Can two of them, or an optional one, be passed to `rename`? | **No: `Optional` of a `~Escapable` value crashed the compiler.** One value that holds all four vnodes works, and gives access to one at a time. That is better in any case, as two of the four may be the same. **Two plain `inout` ones work**, for `remove` |
| Can the lock stand beside the node, and be shared by several vnodes? | Yes |
| Do four locks inside each other, with typed throws, compile? | Yes |

## A vnode's life

```swift
// [kernel] sketch, services/vfs
public struct Vnode: ~Copyable, Used {
    let kind: VnodeKind                     // file, directory, link, character device, fifo, socket
    let mount: Ref<Mount>
    let id: UInt64                          // the inode number, or what stands for it
    let table: VnodeTable                   // the filesystem's functions, without types
    let node: Atomic<UInt>                  // the filesystem's node, of its own type, behind an address. 0: dead
    let life: SpinLock<Life>                // stage, what is mounted here, writers and text users, and
                                            // `lock: Ref<VnodeLock>`: a `SharedLock` of its own, or a group's: snapshots, `nullfs`
    let ranges: SpinLock<RangeList>         // for reading and writing
}
```

| Stage | Means | Who moves it on |
|---|---|---|
| *making* | In its mount's table, so that a second thread that looks for it waits | Who makes it |
| *active* | It has uses | The last use |
| *cached* | None, but still in the table with its node. A new use makes it active again | A new use; or somebody who needs the memory |
| *reclaiming* | Its filesystem writes back what is left and frees the node. Whoever looks for the number waits, and then makes a new one | Who reclaims. It leaves the table as it becomes *dead* |
| *dead* | It has no node. It may still have uses: open files after a forced unmount or `revoke` | The last `Ref` |

- **All moves are made under the lock of the mount's table**, rank 28. `life`, rank 30, is taken inside it. So finding, using and reclaiming cannot cross. **This state machine is generic over the world that the checker supplies**, as [11](../design/11-storage.md) wants and `SharedLock`'s steps are already. *Built* in `services/vfs/Life.swift` and `Gates.swift`, not in `lib/`: it sleeps, and that is `core`'s.
- **`Use<Vnode>`** keeps it active. **`Ref<Vnode>`** keeps only its memory: the table has one, and does not count as a user. This is stock's use count and hold count, as two types.
- **The last use.** `Use` gives back all but the last by itself. The last one is given back **under the table's lock**, by the vnode's own code, so the count and the stage change in one step:
  1. If the vnode is *reclaiming* or *dead*, the count goes to 0 and nothing else changes. If `needsLastUse(node)` says no, the count goes to 0 and the stage to *cached*. The answer was noted at the end of the last hold of the vnode's lock, so nobody looks at the node. Others give back their uses without the table's lock, so **"give back unless it is the last" is one step**, and the answer is read only **after an acquiring read of the newest count**. Otherwise the last one could miss what another wrote. The checker found both.
  2. Otherwise the use stays, and `lastUse` runs under the exclusive lock, in the write section's second class. `lookAgain` does it again.
  3. It says *keep*: back to 1, where the answer should now be no. It says *reclaim*: if the count is still 1 and the stage still *active*, the vnode is reclaimed at once, so that the free inode number finds no old vnode. If it is *reclaiming* already, a `kill` waits for our lock and does the rest: only give the use back.
- If a new use came meanwhile, step 3 only gives one back. `lastUse` may therefore run more than once for a file, and must not mind. `needsLastUse` stays true for a file without links, so that it is never kept as *cached*.
- **When it is put off**: `Use.end` looks at the [list of what this thread holds](syscall-path.md#waiting-signals-and-restarts). If there is any lock that sleeps, such as a vnode's or an address space's, or the write section is closed, the use goes to the *vnode ender*, a thread of its own, apart from the [other ender](address-spaces.md#uses). That thread waits for no lock and no write section: what it cannot have, it tries again after 100 ms. An error from `lastUse` is kept for the mount and logged, and the use is given back: a second try would only fail again. Each mount has its own list of these. Who takes one off marks it as in progress, and unmount, which works on the list too, waits for those.
- M2 keeps all *cached* ones until their file is removed or the mount ends: the nodes of `tmpfs` are in memory anyway. The bounds and who reclaims come with M3's shrinkers. The stage is there now, and a test reclaims at random.

### Finding one by number

`mount.vnode(id, how, &context)`, for the layer and for filesystems, under the table's lock:

| Found | Do |
|---|---|
| Nothing | Refused with `EBUSY` if the mount is being unmounted **by force**, unless `how` has *needed to finish*. Else enter it as *making*, let go of the lock, call the filesystem's `node(id)`, which may read a disk. On success *active*; on failure take it out. Wake those that wait |
| *making*, *reclaiming* | Wait on the table's list, and begin again. With *do not wait* in `how`: say that it is busy |
| *active*, *cached* | Add a use |

**Who asks with a vnode locked asks for a child of it, never for itself**, or says *do not wait*. So `.` never comes here: the walk and every change see that name themselves, and go on with the `Use` they have. Otherwise the wait for *reclaiming* could close a cycle: `kill` waits for the parent, somebody who holds the parent waits for the child, and the child's holder waits here.

**A new file**: `mount.make(id, node) { file, context in … }` enters the number as *making* (refused like above) and gives the closure the vnode, locked. It becomes *active* only when the closure has returned. An old vnode with that number, whose `lastUse` said *reclaim* while somebody took a new use, is killed first. That waits for a lock with the directory held, but only for one whose holders wait for nothing else: the old file has no name left.

**All of them**: `mount.forEachVnode { vnode in … }` hands out a `Use` of each in turn, and is not troubled by vnodes that come and go.

One node never has two vnodes. In stock this is `vfs_hash_insert`, where both make one, and one is thrown away.

### Death

`kill(vnode)`, for a forced unmount and `revoke`:

1. Enter the write section's second class. Under the table's lock: stage *reclaiming*, so that who looks for the number now waits, and gets a new one. Take the exclusive lock, so every operation under way ends first. Nobody waits for something slow (a fifo, a terminal) while holding it.
2. Under it: `lastUse`, if it is due or somebody still uses the file, so that a file without links is freed on disk. Then the layer writes back its pages, `reclaim` is called, and the node goes. Stage *dead*, out of the table.
3. Wake those that wait for something slow (a function of `FileBody` that comes with *Files and descriptors*; *not built yet*, and so is the write-back of the file's memory object). They find it dead. `kill` keeps a `Ref` to the pipe or terminal for that, taken before the node goes.
4. **Every later lock fails**, since it finds no node. What a caller sees is one table, from stock's `dead_vnodeops`:

| On a dead vnode | |
|---|---|
| `read` | `ENXIO`; 0 for a terminal |
| `write` | `ENXIO` |
| Lookup in it | `ENOTDIR` |
| `rename` | `EXDEV` |
| Open, close | Succeed |
| Others | `EBADF` |

Its memory object is marked dead. Mapped pages stay readable if they are in memory, and any other gives `SIGBUS`, also a hole.

## Locks on a vnode

```swift
extension Vnode {
    borrowing func withShared<F, R, E>(_: F.Type, _ context: inout Sleepable, _ body: (borrowing Locked<F>, inout Sleepable) throws(E) -> R) throws(E) -> R
    borrowing func withExclusive<F, R, E>(…, (inout Locked<F>, …) …)
}
```

- They end with the closure, and are not recursive: taking one twice is a panic that names the vnode.
- **Each thread has a list of the vnodes that it holds locked**, at most 8, in every build. It finds a lock that is taken twice, which the sleep locks themselves do not for a shared one. It decides whether a last use must be put off, and whether a copy may touch program memory. A lock shared by a group is taken once for all: the list knows the group. Holding it shared and wanting it exclusively through another vnode is a panic.
- **A filesystem gives a vnode another lock** by `join(_:)`, with both locks held, and `leave(for:)`, as snapshots do with files that are in use. **The change happens at the end of the hold**: whoever has the new lock may use the vnode at once. The lock is read, with a `Ref`, under a spin lock. **Everybody who has taken it looks whether it is still the vnode's**, whether they waited or not, and otherwise lets go and begins again. At the end the one that was taken is released.
- `tryExclusive` never waits, and may be used in any order.
- *Built* as `GroupLocked` in `core/exec`, for any object: this layer has no `unsafe`. What a filesystem says to `needsLastUse` is asked just before each hold ends, and noted in the vnode, so that nobody looks at a node without its lock.
- L5's code outside a filesystem uses `Locked` without a type, which has the table's functions as methods: `vnode.withShared(&context) { file, context in try file.status(…) }`.
- **Order**, for all who wait: a directory before what is in it. Two that are neither: only in `rename`, and in `link`, which holds the directory and then the file. It looks at the file's kind first, since a directory cannot be linked (`EPERM`). No path holds a covered directory and the root of what covers it.
- **`..`**: note the number, let go of the child, **and only then** ask the mount for the parent's vnode. Then look once more whether the child still names that parent, as `ufs_lookup` does. So a walk never holds a child while it waits for a parent. The child may be moved or removed meanwhile, and that is as on stock.
- **Under a vnode's lock no program memory is touched**, since a fault could need the same vnode. That is a debug check in every copy ([`syscall-path`](syscall-path.md#memory-of-the-program)).

## What a filesystem writes

```swift
public protocol FileSystem {
    associatedtype Volume: ~Copyable                    // a mount's own state
    associatedtype Node: ~Copyable                      // a vnode's
    // shared lock
    static func lookup(_ directory: borrowing Locked<Self>, _ name: Name, _: inout Sleepable) throws(Refusal) -> UInt64      // the number
    static func attributes(_ file: borrowing Locked<Self>) -> FileAttributes                    // owner, group and mode
    static func status, readLink, readDirectory, read
    // exclusive lock
    static func find(_ directory: inout Locked<Self>, _ name: Name, for: Purpose, _: inout Sleepable) throws(Refusal) -> Place
    static func create(_ directory: inout Locked<Self>, at: consuming Place, _ new: NewNode, _: inout Sleepable) throws(Refusal) -> Use<Vnode>
    static func remove(_ directory: inout Locked<Self>, at: consuming Place, _ file: inout Locked<Self>, _: inout Sleepable) throws(Refusal)
    static func link, removeDirectory, makeLink
    static func rename(_ nodes: inout RenameSet, from: consuming Place, to: consuming Place, _: inout Sleepable) throws(Refusal)
    static func settle(_ directory: inout Locked<Self>, …)               // after a change, with only the directory locked
    static func setStatus, write, truncate, synchronise
    // life
    static func node(_ volume: borrowing Volume, _ id: UInt64, _: inout Sleepable) throws(Refusal) -> Node
    static func needsLastUse(_ file: borrowing Locked<Self>) -> Bool                            // a look, at the end of each hold
    static func lastUse(_ file: inout Locked<Self>, _: inout Sleepable) throws(Refusal) -> Fate // keep, reclaim
    static func reclaim(_ file: inout Locked<Self>, _: inout Sleepable)                         // the node itself ends after it
    static func beforeRetry(_ mount: borrowing Mount, _ work: Retry, _: inout Sleepable)        // inside the write section, no lock held
    static func root, statistics, synchroniseAll, unmount
}
public enum Refusal: Error { case errno(Errno), lookAgain(first: Retry?) }
```

- **`Retry`** is `.memory`, which the layer itself waits for, holding nothing but a file's range and its offset's flag, or `.work(kind, four numbers)`, which only the filesystem understands. Soft updates need up to four inodes.
- `Locked` leads to the vnode's mount, and so to `vnode`, `make`, `forEachVnode`, `walk` and the write section. A filesystem calls those itself: UFS makes inodes, and its snapshots create files.
- **`lookAgain`** begins a call with a path at the path's start, after a look at `attention`. A call on an open file (`write`, `ftruncate`, `fsync`) repeats the one step. **Both leave the write section first**, and enter it again after the walk: a walk may wait for an unmount, which waits for the section. A filesystem says `lookAgain` only if the step has changed nothing. A `write` that has moved some bytes returns their number instead, and the layer goes on from there. After 100 times there is a log line, and it goes on.

- **Whatever a filesystem leaves out has stock's answer**, as a default in an extension: `EOPNOTSUPP` for most, `EINVAL` for `readLink` and `pathconf`.
- `find` returns `.found(id, Place)` or `.absent(Place)`. A `Place` is two words that only the filesystem understands. It cannot be copied, and is consumed by the change. The layer checks, in a debug build, that it is used with the directory and under the lock it was made with: the lock counts its exclusive holds.
- **Lookups return numbers, not vnodes.** The layer turns the number into a vnode with the directory's lock still held, so a file cannot go between the two. For a filesystem like `devfs` the number is its own entry's.
- **Permission is the layer's**: `authorize(.search(), credential, on: directory)` and its sisters give the token that `lookup`, `create` and the others take. **A filesystem never sees a token**: the methods of `LockedVnode`, the untyped `Locked`, take it, check what it is for, and call the filesystem. A filesystem supplies the owner, group and mode by `attributes`. One with rules of its own (ACLs) gets a function for them when it comes.
- `create` also makes directories. The name of a file in its directory, for `getcwd`, the layer finds with `readDirectory`, as stock.
- `FileSystem.name` tells filesystems apart, and no two have the same.
- `read` and `write` move data between the file and a `DataMover`: the kernel's memory or `HeldPages`, never a program's address.

## Along a path

`walk(from:, path, options, caller, &context)` returns a file. What a change needs, the directory and the name, stays inside the layer: `createDirectory`, `createNode`, `createSymbolicLink`, `createLink`, `openOrCreate`, `unlink`, `removeDirectory` and `rename` walk themselves. The steps:

1. The path is copied in by L6. An empty one is `ENOENT`, unless `AT_EMPTY_PATH`.
2. Begin at the root, the current directory or the descriptor's directory. In capability mode, every path without a descriptor, absolute or not, is `ECAPMODE`, before it is looked at. With a descriptor, or with `RESOLVE_BENEATH`, an absolute path is `ENOTCAPABLE`, and so is `..` to a directory that this walk has not visited itself. The walk keeps the list of those, as stock's tracker: a count would not do, since directories move.
3. For each name but the last: under the directory's shared lock, permission to search, `lookup`, the vnode by its number. Let go. If something is mounted there, go to that mount's root. `..` at a mount's root goes to the directory it covers, and at the process's root it stays. If it is a link, put its text in front of what is left: at most 32, then `ELOOP`.
4. The last name: a plain lookup returns a `Use` with no lock held. A change returns the **directory**, as a `Use`, and the name.

- **At most one vnode is locked during a walk.** Stock holds the directory until it has the child's lock. Here the child has a `Use`, which keeps it alive, and not its place. So between two names somebody may move it. Stock's fast walk through its name cache has the same window.
- **What the last name may be** is stock's: `.` and `..` cannot be removed or renamed (`EINVAL`), a directory with something mounted on it cannot be removed (`EBUSY`) nor renamed (`EXDEV`). That is looked at under its own exclusive lock.
- **A change locks the directory exclusively and calls `find` there.** So nobody trusts what the walk saw. If the directory has been removed meanwhile, `find` says `ENOENT`, as stock.
- `unlink`: directory exclusive, `find`, the vnode by its number, that one exclusive, `remove`. `open` with `O_CREAT`: the same with `find`, and `create` if it is absent, all under one lock. So `O_EXCL` holds. If the name is there, let go of the directory **and the write section**, keep the `Use` of the file found, and open that as without `O_CREAT`. The name is not looked up again, since it may be gone. A link goes on with the walk, and a fifo may make us wait.
- **`..` at a root does not go into what is mounted on it**, as on stock. At the root of a mount that was taken away by force it is `ENOTDIR`, as from every dead directory.
- **`EROFS` comes late**, behind `ENOENT` and `EEXIST`, as stock reports them. So a change enters the write section without a look at read-only, and looks with the directory locked. The mount cannot become read-only in between.
- **Work before another try belongs to the mount that asked.** A walk goes through several, so it notes which one it asked last, also when `..` leaves a mount and when `open` follows a link.
- `openOrCreate` says whether it made the file. The checks for opening one that was there (permission, truncation, `ETXTBSY`) are the caller's.
- **Stack**: the kernel's is 16 KiB, and a rename holds four vnodes, one call within the other. So taking and giving back a lock are functions of their own, not inlined, and so are the steps before the files are locked. The boot test fails if more than 8 KiB are in use when a rename reaches the test filesystem; it is 6.2 to 6.7 KiB, the test's own 1.3 KiB included. *Left for later*: UFS lies deeper, measure it there again.
- There is **no name cache** in M2. `tmpfs` and `devfs` find a name in memory. The cache comes with M3's `reclamation`, as its first user, in front of `lookup`.

**Rename** needs two directories, and up to two files:

1. Walk to both directories. Not the same mount: `EXDEV`. **Now enter the write section.** Every return to this step leaves it.
2. **If the directories differ**, take the mount's *rename lock*, and keep it until all else is let go. From now on no directory of this mount changes its parent. Look both names up, under one shared lock at a time, and note the numbers.
3. Walk up by `..` from **both** directories to the root, one shared lock at a time. The source is above the target directory, or is it: `EINVAL`. The target is above the source directory, or is it: it is not empty, so `ENOTEMPTY`, or `EISDIR` if the source is no directory.
4. **Lock the directories in the order of the tree**: the one above first. If neither is above the other, look at where their two ways up meet, and compare the numbers of the two children *there*: the directory below the lower one is first.
5. `find` in both. Other numbers than in 2: let go of everything, look at `attention`, begin again at 1. From the kinds of the two files, which never change, comes `ENOTDIR` or `EISDIR` before either is locked.
6. Lock the source and the target: directories by number, the lower first, and other files by the address of their lock, since a group may share one. `rename`, with all of them in one `RenameSet`, which also lends a directory and a file together.

Two may be one: the directories, or source and target, where stock does nothing and succeeds. Within one directory no parent changes, so it needs neither the lock nor the walks: lock it, `find` twice, then 5 and 6.

**Why there is no cycle.** Call a rename between directories *C*; the mount has one at a time.

- **Files that are no directories are in no cycle.** Who holds one waits only for another such file, later in one order. `unlink` and `link` hold a directory and wait for a file, and never the other way. So a cycle would have directories only.
- *Everybody else* who waits for a directory with others locked waits for a **child** of one it holds, or, in a rename within a directory, for a **sibling with a higher number**, holding the parent. Nobody waits for a parent with a child locked: `..` is [looked up without](#finding-one-by-number). While a directory is held, its children stay its children. So these alone have no cycle: they go down, or to a higher number among siblings.
- **From any vnode *v*, a chain of such waits stays in the tree below *v*, or goes to a higher sibling and stays below that.** To go to a sibling, it must hold the parent of both.
- *C holds A and waits for B.* A chain from B back to A would need A below B, or below a sibling of B with a higher number. The first is excluded, since the upper one is taken first. In the second case B and that sibling are the two children at which step 4 compares, and B's is the lower: then B would have been first.
- *C holds A and B, and waits for the source or the target.* Their parent is A or B, which C holds itself, so no chain can go to a sibling of theirs. It stays below them, and by step 3 nothing that C holds is there.
- A directory and another file are never locked as a pair: the file could be in that directory by a second link.

The checker runs this with one rename between directories, one within, and one removal: each two of them within two preemptions, and all three within one, since more are too many states. *Built* as `TreeWorld` and `RenameWorld`, which the kernel and the models run alike. The models do not have the walk itself, links, nor the creation of names: those have the boot test, with seven threads.

## Mounts

```swift
public struct Mount: ~Copyable, Counted {
    let table: SpinLock<MountTable>         // number → vnode, by hash; the wait list for making and reclaiming
    let crossings: Gate                     // who is on the way through its root
    let writes: WriteGate                   // the write section
    let renames: SleepLock<Void>
    let covered: Use<Vnode>?                // the directory it is mounted on
}
```

- The list of mounts, and what covers what, is under one `SharedLock`. A walk does not take it: the vnode's `life` names the mount, with a `Ref`. It enters the mount's `crossings` before it asks for the root, with no vnode locked and outside the write section, and leaves when it has a `Use` of it. If `crossings` is closed it waits, holding nothing, and then looks at `life` again.
- **Mounting**: with the directory locked exclusively, and nothing mounted there yet (`EBUSY`), `life` names the new mount. Removing and renaming that directory take the same lock.
- **The write section** is entered before any vnode lock, by every change; reading does not enter it. Its wait ends only for *end*, since a file's range may be held: stock's can be interrupted, and a program could see that during a snapshot. *Suspend* closes it for the first class, waits until it is empty, then does the same for the second class: `lastUse` and write-back, which others wait for. **Nobody waits for it while holding a vnode**: the second class tries, and puts off what it cannot do. The thread that suspended is let in. M2 uses all this for unmounting and remounting read-only.
- **Unmount**, holding the list of mounts:
  1. Close `crossings` and wait until nobody is in it. Walks that come now wait for the outcome, as on stock. The covered directory still names the mount.
  2. The ender [finishes](address-spaces.md#uses), and then the last uses of this mount that were put off are done here.
  3. *Without force*: any vnode in use, the root too, is `EBUSY`: open `crossings`, and all goes on as before. If none is in use, nobody is left who could ask for one, and the table refuses from the same step on.
  4. *With force*: suspend the write section, as its owner. The table refuses new vnodes. [`kill`](#death) each, and wait for those in *making*.
  5. Reclaim what is *cached*. The filesystem's `unmount`. **Now the covered directory no longer names the mount**, and those that wait at `crossings` go on into the directory below. The use of that directory ends.
- A mounted `Mount` has a `Ref` to itself, which its vnodes share, until it is unmounted. A forced unmount leaves what is mounted inside it, as on stock.
- **Left for *Calls***: remounting read-only does not look for files that are open for writing (`EBUSY` on stock), and nothing refuses to unmount the root.
- The root filesystem is `tmpfs`, unpacked from a `ustar` archive that the loader preloads. `vfs.root.mountfrom` is read as on stock. The archive reader is **lib** code.

## A file's memory

A vnode offers a [`MemoryObject`](address-spaces.md#the-parts), for `mmap` and `execve`:

- **`tmpfs` keeps its data in an object of the kind `file`, which its node owns.** It is never treated like a program's anonymous memory, or a private mapping could write to it. `read`, `write` and mappings use the same pages, so they agree. The node has a `Ref` to it, and it is born with no uses (`MemoryObject.makeFile`). The object has a `Use` of the vnode as long as any entry **or shadow** uses it ([`address-spaces`](address-spaces.md#what-programs-ask-for)).
- *Built*: a filesystem gives the object by its function `memory`, and `Use<Vnode>.memoryUse` makes of a use of the vnode a use of the object. The object keeps the first use of the vnode that it is given, and `ObjectWorld.releaseOwner` ends it when the object's last use ends.
- UFS will have an object whose pages come from `map` and the disk (M3).
- **Truncating** takes the whole file as its [range](#open-files), so it is never inside somebody's `write`. Under the vnode's exclusive lock it takes the pages out of the object and all page tables ([how](address-spaces.md#the-parts)). So the order is vnode, then objects. A fault never takes a vnode's lock while it holds a claim, or the map.
- Who writes to a program that runs, or runs a file that is open for writing, gets `ETXTBSY`: two counts in `life`.

## Open files

```swift
public struct File: ~Copyable, Used {       // stock's `struct file`: shared by dup, fork and passing it on
    let kind: FileKind                      // vnode, pipe, terminal; later socket, kqueue, …
    let body: Body                          // of a type that conforms to `FileBody`
    let functions: FileFunctions            // read, write, control, status, truncate, close; poll comes with its job
    var mode: OpenMode
    let position: PositionGate              // the offset, and a flag with a wait list
}
public struct Directories: ~Copyable, Used { … }        // root, current directory, jail's root, umask; by process, shared after `rfork`
public struct DescriptorTable: ~Copyable, Used {   // its last use closes every file, with the caller's context
    let slots: SpinLock<Slots>              // rank 30
}
struct Slot { var file: Use<File>; var flags: DescriptorFlags; var rights: CapabilityRights; var ioctls: IoctlLimit; var fcntls: FcntlRights }
```

- **What a file does needs a `Use<File>`**, not only the `File`: without one it may be closed at any moment. The last use takes the body out and gives it to its own `close`.
- **A look-up** takes the lock, checks the rights, and adds a use to the file. Stock avoids both for a process with one thread. We measure first.
- **Growing**: allocate the larger table with no lock held, take the lock, look again whether it is still needed, move over. Copying at fork works the same way.
- **`close`**: take the slot out under the lock, let go, end the use. The last use calls the file's `close`, which ends the vnode's use. A thread that still reads from that file has its own use, and goes on, as on stock.
- **A descriptor is entered last**, when the file is open, as on stock. So another thread never sees one half-made. And with a full table, `open(O_CREAT)` creates the file and then says `EMFILE`. Stock does that too.
- **The offset**: a `read` without a position of its own holds the file's flag from its look at the offset to its change. **Only for regular files and directories**, as on stock. Terminals, devices, pipes and fifos have no offset that matters: if `cat` held the flag while it waits for a key, and ^Z stopped it, the shell could not read from the same open file.

**Reading and writing**, in this order: the offset's flag; **the range** in the file, shared for reads and exclusive for writes, so that a write is seen as a whole or not at all; then, for each 64 KiB: hold the program's pages, enter the write section if it is a write, lock the vnode, move the data, let go of all three.

- The range lock is stock's, and is there for the reason that is ours: the vnode's lock is not held over the whole `read`.
- `O_APPEND` takes the whole file as its range, and asks for the end under the vnode's lock.

- **The range lock** takes no memory: a vnode has 8 places. Who comes draws a number, gets a place in the order of the numbers, and waits until no range with a lower number is in its way. So none is passed by for ever; with 8 there, the next waits for a place. A `write` takes its own bytes. Stock also takes the whole file for a `write` without a position, which a program cannot see.
- **A truncation** takes the whole file as its range, also the one of `open` with `O_TRUNC`.
- **The program's memory may end in the middle of a part.** What is held is moved, and `Transfer.isCut` says that the call asked for more. A read then fails with `EFAULT` only if the file has more to give, and a write after what was held is written. Stock's `tmpfs` puts a file's size back after a failed write; we do not.

**Pipes**: both ends read and write, as on stock, so a pipe is two directions, each with a spin lock, a ring of pages and two wait lists. The direction into the first descriptor has 64 KiB, the other 4 KiB. The program's pages are held first, so that the copy to and from the ring cannot fault; it is done under the spin lock, a page at a time. Because the lock is let go between pages, one reader or writer at a time *has the buffer*, as with stock's `pipelock`, from its look at what is there to its change of it. Nobody sleeps for data or for room while it has it.

- A write of at most `PIPE_BUF` waits for room for all of it. A `writev` of so little is put together on the stack first.
- A bad buffer takes no bytes out of the pipe and puts none in, part by part, as on stock.
- The last close of an end wakes those who wait at the other. A write without a reader is `EPIPE`, which `write` returns as `WriteFailure.brokenPipe`, for the call to post `SIGPIPE`.

**Added for the file system's calls**, each small, in `services/vfs`:

- **`flock`** (`FileLocks.swift`): a word of holders on each vnode and a wait list; a lock is the open file's, and goes with its last use. Stock's order of errors, and `O_SHLOCK` and `O_EXLOCK` of `open`. POSIX record locks are not built.
- **What the calls ask of a found file** (`Attributes.swift`, `Queries.swift`, `Listing.swift`): `changeStatus`, `checkVnodeAccess`, `statusOf`, the path of a directory, `statfs`'s numbers, and a directory's entries as stock lays them out. Who may change what is decided here, by stock's rules, since a filesystem's `setStatus` only obeys.
- **An immutable file** takes no write from anybody: `open` and `access` say `EPERM` before the permissions are looked at, as stock's filesystems do.
- **`FD_RESOLVE_BENEATH`** is a flag of the descriptor that stays once set, goes with each copy of it and to what is opened from it, and refuses `fchdir`, `fchroot` and the rename of a directory.
- **`copy_file_range`** (`CopyRange.swift`) moves through a page of the kernel's.

## `devfs` and `tmpfs`

- **`devfs`**: a tree in memory, one for each mount, rendered from one list of published nodes. M2 publishes `console`, `null`, `zero`, `full`, `random`, `tty`, `fd/`, `ttyv0` or `ttyu0`, by name, owner and mode as stock. Opening returns a file, or *the same as descriptor 3*, which the layer then copies: that is `/dev/fd/3`. `/dev/tty` stands for the terminal of the process's session, which the terminal's code looks up. A terminal can also be closed by a thread that belongs to no program, such as an ender: then there is no session to look at. Opening a device goes to its own table, through a **gate** ([07](../design/07-lifetimes.md)) in M3.
  - *As built*: how a device node opens is a `DeviceOpener`, a number and a function, which the filesystem hands to the layer (`FileSystem.device`); a driver publishes one with its node. `openPath` returns a file or a descriptor; `/dev/fd/N`'s copy, with stock's `EBADF` and `EACCES`, is its caller's. `random` answers `ENXIO` and says so once in the log: the kernel has no source of random numbers yet, and no weak one stands in. `/dev/tty` is a file on its own node with the terminal's body, not on the terminal's node as stock's clone is.
- **`tmpfs`**: written new, by stock's behaviour, instead of the port that [11](../design/11-storage.md) plans. Its directory is a tree by hash of the name, with a cookie for `getdirentries` that stays good while others remove. Its limits, `statfs` and time stamps are stock's.

### The terminal as built

`services/terminal`: the line discipline is a value (`Discipline`), tested on the host against what stock did with the same input (`Tests/transcript.txt`) and against two plain models. Around it `Tty` sleeps and wakes (`TtySteps.swift`, which the checker runs), and `Console.swift` has one thread that takes the serial port's characters from a ring (`core/exec/ConsoleInput.swift`) through the discipline and sends the output.

- **Which terminal a session has, and its foreground group, the tree keeps** (`SessionTerminal` in each session, under the tree's lock), and the terminal keeps the session by `Ref`. So taking a terminal, changing its group and the check for the background are each one hold of one lock, and the terminal's lock is never held where the tree's is taken.
- **Who calls** is the running thread's process and its signal mask (`programCaller`). A kernel's thread has neither, and then there is no job control. A test may put another function in its place (`setTerminalCaller`).
- **A hang-up** (`terminalSessionEnds`, step 8 of exit) counts up: files opened before read as at their end and refuse writes with `ENXIO`, which is what stock's `revoke` shows. The count is the terminal's, not the vnode's.
- **Output** goes to the UART at most 32 bytes under the console's lock, cut so that no character of UTF-8, escape sequence of up to 16 bytes or `\r\n` is torn by a line of the kernel's log.
- *Left out*: breaks and line errors of the serial port; the line of `^T` (`SIGINFO` is sent); `SIGIO`; the modem's `ioctl`s; queues that are made again when the speed changes; a partial table of character widths; the log of dropped characters.

### `tmpfs` as built

- **A directory** is an `EntryMap` whose key is the name's hash (stock's `fnv_32`) in the high half and a number that only grows in the low one. The key is the cookie, so a reader goes on at the next larger key, whatever was removed. Stock answers `EINVAL` to a cookie whose entry is gone; we go on. `.` and `..` have the cookies 0 and 1. The map takes an entry out without memory (`remove(at:into:)`) and puts the same node back under another key (`insert(_:at:joined:_:)`), so `remove` and `rename` never fail for memory, and a rename has no copy of the 255 bytes of a name on the stack.
- **A node** is found by its number in a map of the mount. It owns its object of the kind `file`, made with **no uses** (`MemoryObject.makeFile`): the use that an object is born with would say that somebody maps it. Its pages are freed only with the last `Ref`, so `reclaim` takes them out (`resize(to: 0)`) before it drops its `Ref`. `tmpfs` counts the pages that have something in them itself, against the mount's limit.
- **No memory**: for a node or a name it is `ENOSPC`, as stock. For a page of a `write` it is a refusal that asks for memory, unless bytes have moved, which are then reported. A `write` that fails leaves the file as long as it was. The last 4 MiB of free memory are not taken (`ENOSPC`).
- *Left for later*: a page that a **fault** puts into a hole of a mapped file is not in that count, and is not held against the limit. Truncating would then take off more than was counted, which traps. *Calls* of `address-spaces`, which first maps a file, has to ask the filesystem for such a page.
- *Left for later*: a directory renamed below itself onto a file is `EINVAL` from the layer, and `ENOTDIR` on stock.
- **Departures from stock**: numbers are not used again (stock's `unrhdr64` too); a directory that a rename replaces is freed (stock leaks it); times are since boot, since the kernel has no clock of the day yet.
- **What the layer has to do**, since `write` gets no credential: clear set-user-ID and set-group-ID on a write, and refuse to open an append-only file for writing without `O_APPEND`. The `securelevel` and the privilege that the `SF_` flags need are the layer's too: `tmpfs` only obeys them.

## The root

At boot, when the loader has preloaded a file of the type `root_archive`:

```
root_archive_load="YES"
root_archive_name="/boot/root.tar"
root_archive_type="root_archive"
```

`vfs.root.mountfrom` and `vfs.root.mountfrom.options` choose the filesystem (only `tmpfs`) and its options. The image unpacks the archive (`lib/archive`: `ustar`, with the `pax` headers that FreeBSD's `tar` writes) through the layer's public calls, so that the root is made as a program would make it. A missing directory is made (mode 0755), a later entry replaces an earlier one, and block devices are skipped, which stock has none of. Then the pages of the archive are given back. Without an archive there is no root. `./kb boot` preloads a test archive; `KANE_ROOT_ARCHIVE` names another, or `none`.

## Lock order

| | |
|---|---|
| Sleep locks, in this order | The offset's flag; a range of a file; *(program memory may be touched up to here)*; the list of mounts; the write section; a mount's renames; vnodes, a directory before what is in it; a filesystem's own; address-space maps |
| Spin 28 | A mount's table |
| Spin 30 | `life`, descriptor slots, pipes, terminals, the console's ring, `WriteGate`, a range list |

An address-space map comes last, but no vnode's holder ever takes one: that would be touching program memory. A fault that needs a file gives the map back first.

## Failures

| Failure | Result |
|---|---|
| No memory for a vnode, file or slot | `ENOMEM`, `ENFILE` or `EMFILE` as stock. Nothing is left in a table |
| `reclaim` or `lastUse` meets an I/O error | It cannot refuse. The error is kept for the mount and logged |
| A lock out of order, a node used after its death, two vnodes for one number | Panic with both paths' names, as far as known |

## Tests

| Where | What |
|---|---|
| Host | The states of vnodes, the write section, ranges and descriptor slots, as lib code. `tmpfs`'s directories |
| Kernel | The layer over `tmpfs`, against a plain model of a tree of names, with random calls. The walk: links, `..`, mounts, 1023 and 1024 bytes |
| Kernel | A filesystem for tests that behaves like UFS: it says `lookAgain` with work at random, has a `lastUse` that writes, takes locks out of order by trying, and reclaims at random |
| Checker | Below |
| Kernel, 4 CPUs | Threads that create, rename, link and remove in the same few directories; forced unmount and `revoke` under that load; failing allocations. Then: no vnode, use or file is left |
| Call tests | Each call on both kernels, on stock's `tmpfs` and ours, with every errno of its manual page that can be reached |

| Model | Planted bugs |
|---|---|
| Two that look for one number, and one that reclaims it | The stage changed outside the table's lock; a waiter that does not begin again |
| The last use against a new one, against `kill` | The count and the stage changed in two steps |
| A rename between directories, one within, and a removal; a file with two links | The rename lock left out; the directories by their own numbers; the walk up from only one side |
| `kill` of a directory against `..`, `.` and a removal in it | The parent, or the directory itself, asked for with the child locked |
| Suspend against a writer whose last use writes, and a `kill` | One class instead of two; waiting for the second with a vnode locked |
| Unmount against a walk that crosses into it | No `crossings`; the table left open |
| `close` against a read and a second `close` | The slot freed after the use is ended |
| Two writers and a reader of ranges, on two places | Looked at and taken in two holds of the lock; no wake at unlock |
| Two writers and a reader of a pipe; a reader that goes away | The buffer given back before the count; no wake of the writers; no wake at close |
| The serial interrupt, a kick and the console's thread | Kicks thrown away; a kick that ends no wait |
| A terminal's reader against input, a signal and the leader's exit; a job that waits to be in front; a full output queue; a drain | Input or a flush wakes nobody; the hang-ups noted at the read; the generation read after the look; sent said before the wire, or never |

## Jobs

| Job | Files in `services/vfs/` | Needs |
|---|---|---|
| Shared, first, by one hand | `Vnode`, `Locked`, `FileSystem`, `Refusal`, `FileSystemTable`, `File`, `DescriptorTable` (`CapabilityRights` is in `services/security`), `Directories`, `FileCaller`; `Method` and `Erased` in `foundation`, `GroupLock`, `Body` and `DataMover` in `core`. *Built* | `syscall-path`'s shared 1 |
| Life and mounts | `Life`, `Gates`: the states; `VnodeNames`, `MountTable`, `Mount`, the vnode ender; the models. *Built* | Shared |
| The test filesystem | `image/TreeFs`: small, in memory, behaves like UFS. *Built* | Shared |
| Walking and changing | `Path`, `Walk`, `Tree`, `TreeRename`, `VnodeTree`, `Rename`, `Changes`; the models. *Built* | Life and mounts; the test filesystem |
| Files and descriptors | `File`, `DescriptorTable`, `Ranges`, `ReadWrite`, `VnodeFile`, `Pipe`, rights. *Built*; named fifos, `fsync`, pipes' `ioctl` and `poll` are not | Shared; `HeldPages` |
| `tmpfs`; the archive and the root | `services/fs-tmpfs/`, `lib/archive` | Life, objects |
| `devfs` and the console terminal | `services/fs-devfs/`, `services/terminal/`; characters from the serial port's interrupt to the terminal, and its signals to a group | Files; the process tree and signals |
| Calls | `contract/syscall/Files.swift`, `Descriptors.swift`, `Mounts.swift` | Each |

## Left out

- The name cache, disk filesystems, POSIX record locks, `kqueue`, ACLs, extended attributes, quotas, `nullfs` and its stacked locks: from M3 on. A filesystem that lies on another shares the lock of the lower one, which `lock` allows.
- `sendfile`, asynchronous I/O: M4 and M5.

## What the owner decided

1. **A walk holds one lock, never two.** Simpler than stock, with one more moment at which another thread's rename can be seen. *Recommended.*
2. **`rename` takes a lock for each mount** when directories differ, instead of stock's way of trying and restarting. Two such renames in one filesystem wait for each other. *Recommended.*
3. **`tmpfs` is written new, and not ported.** It is small, and its data structures would not survive the port. *Recommended.*
4. **Locks on vnodes are ours and not stock's**, against HLD 11, which keeps stock's rules because ported filesystems assume them: ours do not nest, and the layer takes those of `rename`. UFS's port changes at the places in the first table. *Recommended*: stock's rules are what makes this code hard.

## What the first review changed

Fable found eight errors and many gaps, and answered the main question with no: **UFS could not have been written against the first draft.** It had no way to try a lock, to do work before beginning again, to make a vnode and hold it, to walk over a mount's vnodes, to finish a directory after a change, to throw a vnode away at its last use, or to share a lock. All of these are in the interface now.

It also found two ways in which a program could have stopped the kernel with a `rename`, and a deadlock between a last use and an unmount.

**The review of all four together** found that a file with two links could still make `rename` and `unlink` wait for each other, and that ^Z on a program that reads from the terminal would have stopped the shell too.

**The second round** broke `rename` once more, with three programs at once, and found that `kill` could wait in a circle with `..`. The order of `rename` now follows the tree, and has its proof above. Unmounting is written anew: a plain `umount` that fails is no longer seen by anybody. UFS's functions were gone through again; what still had no place (another lock for a vnode in use, asking for a vnode without waiting, what `lookAgain` carries) has one. Then the corrections were checked alone: `rename` held, and `.` against `kill` was the last deadlock.
