# What macOS applications ask of the system

*Survey of 2026-12-25, for stage X0 of [design 16](../design/16-darwin-contract.md). Six games, one browser and five other applications. Cyberpunk 2077 and Baldur's Gate 3 are not in it yet.*

Games are not enough of a sample. The [desktop](../design/17-desktop.md) brings no programs from GTK or Qt, so ordinary applications have to come from macOS too. Six games from GOG, the browser Brave and five other applications were scanned for what they import. Four of the games and Brave were also run, on macOS 27.2.1 on Apple silicon, with Rosetta for programs of x86-64.

## Imports

The lists are [`imports-x86_64.tsv`](darwin-imports/imports-x86_64.tsv) and [`imports-arm64.tsv`](darwin-imports/imports-arm64.tsv), made by [`scan.py`](darwin-imports/scan.py).

| Game | Main program | Symbols, x86-64 | New, in this order | Graphics |
|---|---|---|---|---|
| Pathfinder: Wrath of the Righteous 2.7.0y | x86-64 | 1,594 | 1,594 | Metal, loaded at run time. Unity |
| Return to Monkey Island | x86-64, arm64 | 513 | 172 | Metal and OpenGL |
| Grim Fandango Remastered | x86-64 | 514 | 109 | OpenGL, SDL 2 |
| Pool of Radiance | x86-64 | 538 | 103 | OpenGL, DOSBox 0.74-3-3 and SDL 1.2 |
| Baldur's Gate: Enhanced Edition 2.7.3 | x86-64, arm64 | 724 | 60 | OpenGL |
| Divinity: Original Sin 2 3.6.117 | x86-64 | 892 | 146 | Metal |
| **Together** | | **2,184** | | |

- **129 symbols are in all six.**
- **The first five each add fewer than the one before.** The sixth adds more again: it is another kind of game, with Metal, its own shops and a Touch Bar. The order plays a part too, so this is a hint and no more.
- **On arm64** the two games that have it, with the few arm64 libraries in Pathfinder, import 1,247. Brave and the [other applications](#five-more-applications) are only in that list.
- **`libSystem` is a third of it**, with 732. Next are `libc++` (349), CoreFoundation (149) and OpenGL (135). AppKit has 84.

**What a count does not show.** These numbers are a minimum. An import list has no symbol that is looked up while the program runs, and no Objective-C method. A symbol is also not a measure of work: `_OBJC_CLASS_$_NSWindow` is one line. Pathfinder's libraries for shops are counted too.

### Original Sin 2

It came last. Baldur's Gate 3 is by the same studio, so it is a hint of what that will ask.

- **Its shaders come in both forms:** `metallib` files, some for one kind of GPU, and an archive of shader source, for which it calls `newLibraryWithSource`. So Metal needs a compiler for the source as well, and not only for the first kind.
- **It holds the same game twice**, for any x86-64 CPU and for Haswell and later (`x86_64h`). Both have the same strings, imports and libraries, and only the second has AVX instructions. The loader chooses. Under Rosetta the plain one ran. It is always there, so ours may ignore the other at first.
- **It links GameKit, StoreKit and MultipeerConnectivity outright.** They must exist by name and answer that they are not available.
- It uses Carbon's old multiprocessing calls (`MPCreateSemaphore`), lists other programs' windows and posts mouse events of its own. The last two need a [right](../design/17-desktop.md#rights).
- It imports neither `mach_msg` nor OpenGL's old functions.

## Findings from the games

*From the first five.*

| Finding | Seen in | What follows |
|---|---|---|
| OpenGL carries four of the five, and two use its old fixed functions (`glBegin`, `glMatrixMode`) | All but Pathfinder; the old ones in Pool of Radiance and Baldur's Gate | OpenGL comes before Metal, and needs Mesa's compatibility profile |
| Shaders arrive compiled, in Apple's `metallib` format | Monkey Island | Metal must read that format. A compiler of the shader language's source is not enough |
| All main programs, and all libraries looked at, use the older `LC_DYLD_INFO` fixups | All five, on both ISAs | dyld can begin with one format. [Brave](#brave) needs the chained one as well |
| The start is `LC_UNIXTHREAD`, not `LC_MAIN` | Grim Fandango, and Pool of Radiance's launcher | `lib/macho` has both |
| 36 and 51 symbols of IOKit, mostly for input devices | Baldur's Gate, Grim Fandango | IOKit's HID library is needed for the first games |
| `mach_msg` is imported | Pathfinder, Grim Fandango, Baldur's Gate | Messages are needed for games, not only for services |
| A signature asks for writable, executable memory | DOSBox | A process may be given it. *Not confirmed:* the only such memory seen while it ran was Rosetta's own |
| The signature does not hold | Grim Fandango: GOG's two files were added after it was signed. Pool of Radiance too | A broken signature alone is no reason to refuse a program |

## Running them

Each was started from a shell, left for 40 seconds, sampled and stopped. No picture was taken, so which screen each had reached is not known.

| Game | Result |
|---|---|
| Baldur's Gate | Ran. Loaded its fonts and drew frames through `NSOpenGLContext` |
| Pool of Radiance | Ran. A window over the whole screen, sound open |
| Grim Fandango | Ran, after the owner allowed it in macOS's settings. Before that Gatekeeper ended it after 22 seconds, probably for the two files above. It drew its 3D scene through OpenGL, with shaders compiled from GLSL source, and had sound open |
| Original Sin 2 | Ran for 55 seconds and drew frames with Metal, as one process that started no other |
| Monkey Island, Pathfinder | Not run |

- **The lists are a fair guide.** Beyond what they name, the first two processes loaded OpenGL's library and drivers, CoreAudio's component and, for DOSBox, the plug-in for input devices.
- **Over 1,100 images were in each process.** Nearly all are Apple's libraries, loaded for each other. That is Apple's structure, and not a list of what to build.
- **Grim Fandango's own loop runs in `main`, and takes AppKit's events itself.** It does not do what DOSBox does, and both ways must work.
- **DOSBox and Original Sin 2 run entirely inside AppKit's notice that the launch has finished**, which itself arrives through an Apple Event. Our AppKit must keep that order, and accept a callback that does not return.
- **Baldur's Gate goes on without Steam**, after its library fails to find it.

## Brave

Version 156.1.98.60, for arm64 only. It was chosen because it was installed, and stands for every browser built on Chromium, and for the many applications built on Electron.

| | Symbols |
|---|---|
| Brave, without its updaters | 2,744 |
| Of these, also in one of the games | 929 |
| **New** | **1,815** |
| Games and Brave together | 3,868 |

Brave's own are of arm64. The games are the first five, with what they import on either ISA. Against the three games' arm64 imports alone, 660 are shared, 2,084 are new, and together there are 3,331.

One browser asks for more than five games together. It takes from about 60 libraries: 357 symbols are AppKit's, and there are whole frameworks that no game touches, for printing, passkeys, Bluetooth, text recognition and more. Its framework links nearly all of them outright, and only two weakly. **So they must exist by name, with their classes, before it starts**, even where it never calls them.

### What it asks of the kernel

| Asked for | What follows |
|---|---|
| **A sandbox.** It compiles rules in Apple's sandbox language (`sandbox_compile_string`, `sandbox_apply`) and passes extensions between processes. About 100 rules lie in its text | The largest new item. `authorize` has places for policies ([10](../design/10-process-security.md)), and this needs one that is set by the process on itself, with a compiler for the language in our library |
| **Mach ports as its own transport**, not only to reach services: port sets, notifications, `mach_port_construct`, memory entries, `bootstrap_check_in` | X2 is needed whole |
| **A process for each site** and each service, started with `posix_spawn` and its Darwin attributes | X1 and X2 |
| **JIT**, with `MAP_JIT` and `pthread_jit_write_protect_np`, which makes memory writable for one thread and executable for others | Apple's CPUs do this in hardware. Ours have no equal. *Proposed:* the memory is both, and the call does nothing. That is weaker, and must be said |
| **Exception ports** for its crash reporter, a process of its own | X2 |
| `__ulock_wait` and `__ulock_wake`, called directly | They cannot be left to our `libpthread` alone. LLVM's libc++ declares them, under a permissive licence, which is a source for them by name. It does not declare `__ulock_wait2`, which Ghostty and LM Studio import |
| **The chained form of fixups** | dyld needs both forms. The games had only the older |
| `kevent64`, guarded descriptors, `fileport`, `clonefile`, `csops`, task identity tokens | Small, one by one |
| **Private calls of Apple's**: `CGSSetWindowAlpha`, `SLSGetDisplayLink`, `responsibility_…` and others | A published list of private calls that we do have. The rest fails by name |

### Running it

Without a window, with a new profile, no network and a page from the disk, that computes in JavaScript and asks for WebGL:

| Set-up | JavaScript | WebGL |
|---|---|---|
| As it comes | Ran | On Metal |
| `--use-angle=swiftshader` | Ran | **On the CPU**, by the Vulkan implementation that it brings along |
| `--disable-gpu` | Ran | None |
| `--disable-gpu --no-sandbox --js-flags=--jitless` | Ran | None |

**So a first Brave needs no Metal, no GPU, no sandbox and no JIT.** Each can be added as its own step:

1. No window, as in the last row: a test of processes, Mach messages and libraries.
2. A window, drawn by the CPU.
3. JIT.
4. **The sandbox. Before this it is a test and not a browser for use.** It opens hostile pages, and must not do so without one.
5. The GPU, by Metal.

What was not tried: a window, a real site, video, sound, and extensions.

### A browser by another way

Chromium's source is open, and FreeBSD's ports carry it. It has one inner interface for window systems, with a back end for each. A back end for [our window protocol](../design/17-desktop.md#the-protocol) would give a native browser that needs neither Mach, nor AppKit, nor the 60 frameworks, and whose sandbox on FreeBSD would be ours to do with Capsicum. *From general knowledge, not checked:* how much of X11, D-Bus and GTK can be left out of that port, and how it is sandboxed today.

*Recommended:* **Chromium as the browser to use, and Brave from macOS as the test of compatibility.** The first can come with the desktop. The second is far off, and what it proves goes for a great many other applications.

## Five more applications

All were installed already. They were scanned on arm64 and not run.

| Application | Stands for | Symbols | In no other | From AppKit | AppKit classes it subclasses |
|---|---|---|---|---|---|
| Zed 1.33.0 | An editor that draws everything itself | 1,361 | 128 | 83 | 1 |
| Blender 5.3.1 | A large tool, mostly portable code | 2,349 | 780 | 75 | 6 |
| Ghostty 1.4.0 | SwiftUI | 2,744 | 2,014 | 92 | 6 |
| LM Studio 0.4.32 | Electron | 3,528 | 581 | 364 | 12 |
| Affinity Photo 2.6.5 | A commercial application made for the Mac | 1,939 | 610 | 229 | 45 |

With Brave and the games, that is 7,967 symbols on arm64. Without Ghostty it would be 5,953.

- **Zed is the smallest step from the games to an application.** It subclasses `NSView` and nothing more, and draws with Metal.
- **SwiftUI is a world of its own.** 716 of Ghostty's symbols are SwiftUI's and 191 are of AppIntents, and it links both outright. *Proposed:* applications made with SwiftUI are not promised until the rest works.
- **Electron is Chromium again.** LM Studio shares 2,379 of its symbols with Brave, its sandbox among them. What makes one run serves the other.
- **Affinity is the test of AppKit.** It brings 507 nib files, and subclasses 45 of AppKit's classes, down to the cells in tables and combo boxes. It also links WebKit and StoreKit outright, and asks for iCloud. Those must exist by name and answer that they are not available.
- **Together the nine subclass 57 classes of AppKit.** So an AppKit that can be called but not subclassed is not enough. [A test](swift-appkit-subclassing/README.md) shows what that asks of one written in Swift, and [another](objc-appkit/README.md) that one in Objective-C needs no rules.
- **Chromium also subclasses classes that Apple never documented**, `NSThemeFrame` and `NSNextStepFrame`, which draw a window's frame. Brave and LM Studio need them by name.
- **All five import Metal outright, and none uses OpenGL's old fixed functions.** For applications Metal matters more than it does for the games.
- **All five ask for macOS 13 or older.** Four use the chained fixups, and Affinity's own framework the older ones.

## The order this suggests

1. Pool of Radiance: a small program, old interfaces, OpenGL.
2. Baldur's Gate, the first that runs on both ISAs.
3. Grim Fandango, which is x86-64 only.
4. Monkey Island and Pathfinder, with Metal. Then Original Sin 2, which also needs shaders compiled from source.

Among applications: Zed first, then Blender, then Brave with a window and LM Studio, then Affinity. Ghostty comes last.

Brave without a window can be tried beside the first of them, and its later steps beside the rest.

`DOSBox -version` prints and ends without a window. It is the smallest test of a real game's program, but its libraries, AppKit and CoreMIDI among them, must exist before it starts. So it belongs at the beginning of X4, and not in X1.

## Repeating it

On a Mac with Xcode, for each ISA:

```sh
python3 -I scan.py x86_64 "pathfinder=/Applications/…/Wrath.app" "grim-fandango=/Applications/…" > imports-x86_64.tsv
```

The order of the arguments is the order of the columns, and of the count of new symbols. On arm64, `--skip` left out what only updates the application: `Sparkle.framework`, `Squirrel.framework`, `Mantle.framework`, `ReactiveObjC.framework`, `BraveUpdater.app` and `com.brave.Browser.UpdaterPrivilegedHelper`. A symbol that a plug-in takes from its own program, as Blender's do from its Python, is not counted.

## To do

- Cyberpunk 2077 and Baldur's Gate 3. Both are new and large, and may change the findings.
- Running the five other applications, to see what they load beyond their lists.
- Whether Chromium's port can be built without X11, D-Bus and GTK.
- Which Objective-C methods the games call.
- Whether Original Sin 2 compiles its shader source, or uses only the compiled files.
