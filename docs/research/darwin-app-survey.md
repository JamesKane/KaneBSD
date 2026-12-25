# What macOS games ask of the system

*Survey of 2026-12-25, for stage X0 of [design 16](../design/16-darwin-contract.md). Five of the applications wanted so far. Cyberpunk 2077 and Baldur's Gate 3 are not in it yet.*

Five games from GOG were scanned for what they import. Two of them were also run, on macOS 27.2.1 on Apple silicon, with Rosetta for programs of x86-64.

## Imports

The lists are [`imports-x86_64.tsv`](darwin-imports/imports-x86_64.tsv) and [`imports-arm64.tsv`](darwin-imports/imports-arm64.tsv), made by [`scan.py`](darwin-imports/scan.py).

| Game | Main program | Symbols, x86-64 | New, in this order | Graphics |
|---|---|---|---|---|
| Pathfinder: Wrath of the Righteous 2.7.0y | x86-64 | 1,594 | 1,594 | Metal, loaded at run time. Unity |
| Return to Monkey Island | x86-64, arm64 | 513 | 172 | Metal and OpenGL |
| Grim Fandango Remastered | x86-64 | 514 | 109 | OpenGL, SDL 2 |
| Pool of Radiance | x86-64 | 538 | 103 | OpenGL, DOSBox 0.74-3-3 and SDL 1.2 |
| Baldur's Gate: Enhanced Edition 2.7.3 | x86-64, arm64 | 724 | 60 | OpenGL |
| **Together** | | **2,038** | | |

- **133 symbols are in all five.**
- **Each game adds fewer than the one before.** Five games are few, and the order plays a part, so this is a hint and no more.
- **On arm64** the two games that have it, with the few arm64 libraries in Pathfinder, import 1,247.
- **`libSystem` is a third of it**, with 702. Next are `libc++` (327), CoreFoundation (136) and OpenGL (135). AppKit has 72.

**What a count does not show.** These numbers are a minimum. An import list has no symbol that is looked up while the program runs, and no Objective-C method. A symbol is also not a measure of work: `_OBJC_CLASS_$_NSWindow` is one line. Pathfinder's libraries for shops are counted too.

## Findings

| Finding | Seen in | What follows |
|---|---|---|
| OpenGL carries four of the five, and two use its old fixed functions (`glBegin`, `glMatrixMode`) | All but Pathfinder; the old ones in Pool of Radiance and Baldur's Gate | OpenGL comes before Metal, and needs Mesa's compatibility profile |
| Shaders arrive compiled, in Apple's `metallib` format | Monkey Island | Metal must read that format. A compiler of the shader language's source is not enough |
| All main programs, and all libraries looked at, use the older `LC_DYLD_INFO` fixups | All five, on both ISAs | dyld can begin with one format. New applications will need the chained one as well |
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
| Grim Fandango | macOS's Gatekeeper ended it after 22 seconds, before any output. The two files above are the probable reason |
| Monkey Island, Pathfinder | Not run |

- **The lists are a fair guide.** Beyond what they name, the two processes loaded OpenGL's library and drivers, CoreAudio's component and, for DOSBox, the plug-in for input devices.
- **Over 1,100 images were in each process.** Nearly all are Apple's libraries, loaded for each other. That is Apple's structure, and not a list of what to build.
- **DOSBox runs entirely inside AppKit's notice that the launch has finished**, which itself arrives through an Apple Event. Our AppKit must keep that order, and accept a callback that does not return.
- **Baldur's Gate goes on without Steam**, after its library fails to find it.

## The order this suggests

1. Pool of Radiance: a small program, old interfaces, OpenGL.
2. Baldur's Gate, the first that runs on both ISAs.
3. Grim Fandango, which is x86-64 only.
4. Monkey Island and Pathfinder, with Metal.

`DOSBox -version` prints and ends without a window. It is the smallest test of a real game's program, but its libraries, AppKit and CoreMIDI among them, must exist before it starts. So it belongs at the beginning of X4, and not in X1.

## Repeating it

On a Mac with Xcode, for each ISA:

```sh
python3 -I scan.py x86_64 "pathfinder=/Applications/…/Wrath.app" "grim-fandango=/Applications/…" > imports-x86_64.tsv
```

The order of the arguments is the order of the columns, and of the count of new symbols.

## To do

- Cyberpunk 2077 and Baldur's Gate 3. Both are new and large, and may change the findings.
- Which Objective-C methods the games call.
- Grim Fandango's run, once macOS allows it.
