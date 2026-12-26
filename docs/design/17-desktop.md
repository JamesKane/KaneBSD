# 17 The desktop

*Accepted by the owner on 2026-12-25. Nothing here is built, apart from a mockup. It describes a project beside the kernel, with a repository of its own, and moves there when that exists. What it asks of the kernel stays here.*

**Purpose.** One desktop over both userlands: it behaves as Mac OS X did in the years of Snow Leopard, looks like itself, and runs Mac applications as equals of our own.

## Settled by the owner

All on 2026-12-25:

| Decision | What it means |
|---|---|
| **One desktop, ours** | FreeBSD's userland is the Unix below it: shells, tools, servers. It brings no graphical programs |
| **Nothing from freedesktop.org's desktop** | No Wayland, X11, D-Bus, XDG directories or portals. No GTK, no Qt |
| **Mesa and libdrm stay** | Below OpenGL and Metal, and seen by no application |
| **Aqua's behaviour, an original look** | Apple's guidelines of 2008 are the baseline for behaviour. No artwork, icon, font or product name of Apple's is used, nor Aqua's exact appearance |
| **Modern features stay** | Search, tabs, tags, snapping, workspaces, high resolution, dark appearance |
| **AppKit in Objective-C, in Otorongo** | One source for our own programs and for Mac programs, which subclass it freely. What uses it in the shell and our applications is in Objective-C too, and the rest stays in Swift |
| **Otorongo stays one project, in a repository of its own** | It gets a second window system, ours, beside Wayland's. It is not forked, so a repair serves AbyssBSD and KaneBSD alike |
| **cairo stays** | Below CoreGraphics, with the pixman it needs, and seen by no application |
| **Spatial folders** | One folder is one window, which stays where it was put. Browsing is a different kind of window |

**What this costs.** Programs written for GTK, Qt or X11 do not run. There is no web browser until [Chromium is ported to this desktop, or a Mac build of one runs](../research/darwin-app-survey.md#a-browser-by-another-way). Keyboard layouts, choice of fonts and storage of settings are ours to write.

## The mockup

| Day | Night | Folders |
|---|---|---|
| ![Saving a document](17-desktop/day.png) | ![Settings and search](17-desktop/night.png) | ![Folder windows and a browser](17-desktop/folders.png) |

Accepted as a draft of the look. It fixes no size and no colour.

## Structure

```text
  our shell and applications            Mac applications, with
  menu bar · dock · files ·             Foundation · CoreText · CGL ·
  settings · search                     CoreAnimation · Metal
         │                                     │
  ┌──────┴─────────────── the kits ────────────┴──────┐
  │ AppKit · CoreGraphics · text · theme · services    │   one source, built twice
  └──────┬──────────────────────────────────────┬─────┘
   ELF, FreeBSD contract               Mach-O, Darwin contract
         │            window protocol           │
 ════════╪══ UNIX socket, shared buffers ═══════╪════════════
         └────────────► window server ◄─────────┘
                        │           │
                   Mesa, libdrm   input devices
 ────────────────────────────────────────────────────────────
  kernel      /dev/dri         /dev/input       inotify, kqueue
```

| Process | Contract | Does |
|---|---|---|
| **Window server** | FreeBSD | Owns the displays, the input devices and the order of windows. Composes. Draws no control |
| **Session** | FreeBSD | Logs in, starts the parts below, starts them again when they fail |
| **Shell**: menu bar, dock, desktop, files, settings, search | FreeBSD | Ordinary clients. A few hold a right that others lack ([below](#rights)) |
| **Applications** | Either | Ordinary clients |

- **Both contracts reach the server in the same way.** Descriptors are shared between them ([16](16-darwin-contract.md#why-l6-is-not-replaced)), so a UNIX socket and a shared buffer serve a Mac program as they are. The desktop does not wait for Mach.
- **The shell is native.** It can be built and used on stock FreeBSD now, before KaneBSD runs a program with a window.
- **A failed shell part costs nothing else.** A failed window server costs the windows on screen. Whether applications can outlive it is [open](#open-questions).

## One AppKit, built twice

**Our own applications and Mac programs use the same AppKit, from one source in Objective-C.** It is built twice, because the two contracts have different file formats and system libraries.

**It begins in Otorongo**, a desktop with an AppKit in Swift on FreeBSD, which is written again there in Objective-C. Otorongo is by the same owner and under BSD-2-Clause. It has [a repository of its own](https://github.com/JamesKane/Otorongo), and AbyssBSD takes it from there as a submodule.

| Part of Otorongo | Here |
|---|---|
| **The kits**: AppKit (177 public types), CoreGraphics, text, the theme's machinery, services by name | **Taken**, and AppKit is [written again](#why-objective-c). Only AppKit knows about Wayland, and only behind an interface, `WindowBackend`, which already has a second implementation for tests. Ours is a third |
| **Shell and applications**: menu bar, dock, Finder, login, settings, a text editor, a terminal | **Taken and changed.** 12 of the shell's 81 source files touch Wayland. Folder windows are new: Otorongo has only browsers |
| **Services**: name registry, clipboard, notifications, which program opens what | **Taken**, without the clipboard's side to Wayland. They are shaped like Mach's ports on UNIX sockets, so launchd's side for Mac programs can lead to the same ones |
| **Window server** | **Written anew**, because it is built on wlroots and Wayland. Its measurements, its hostile test clients and its list of lessons are kept |
| D-Bus bridge, portals, XWayland, themes for GTK and Qt | Left out |
| Its look: an exact Aqua of 2002 | Replaced by [ours](#look). It is data, and not code |

### Why Objective-C

**Decided by the owner on 2026-12-25**, in place of an AppKit in Swift: "If that works, we'd write it in Objective-C in the Otorongo project." [It works](../research/objc-appkit/README.md), on stock FreeBSD too.

Mac programs do not only call AppKit, they subclass it: 57 of its classes in the [nine programs looked at](../research/darwin-app-survey.md#five-more-applications), and 45 in Affinity Photo alone. [In Swift](../research/swift-appkit-subclassing/README.md) that works only under four rules, and breaking one crashes the program. In Objective-C it is what the language does. There are no rules to keep, and a later release of the framework may have other fields.

**What it costs:**

- **Swift cannot call Objective-C on FreeBSD.** So whatever uses AppKit is in Objective-C too. In Otorongo that is AppKit (27,800 lines without its tests), 7,700 lines of the shell and 8,800 of the applications: about 44,000 to write again.
- **What does not use AppKit stays in Swift:** the window server, the services, and the rest of the shell and the applications. CoreGraphics, text and the theme (8,600 lines) stay too, behind an interface in C.
- **Programs in Swift on FreeBSD have no AppKit.**

Otorongo's Swift AppKit and its tests remain the description of what the new one does. The branch `appkit-subclassing`, which carries the four rules, is no longer needed.

**The runtime on FreeBSD is `libobjc2`** (MIT). FreeBSD's ports have it.

**Foundation on FreeBSD is at first GNUstep's, linked dynamically**, so that AppKit need not wait for one of ours. The owner's rule: LGPL only if linked dynamically, and GPL never. Its libraries are LGPL, and its tools are GPL and are not used. It is built without `libbfd`, which would make it GPL. The rules are in Otorongo's ADR-0002.

### What it does not settle

- **Foundation for Mac programs.** It must be Mach-O and behave as Apple's does. Ours or GNUstep's, built for Darwin, is open. It belongs to X3, and AppKit for Darwin waits for it.
- **The Objective-C runtime for Mac programs.** They are compiled for Apple's binary interface, and libobjc2 has another. It belongs to X2.
- **What AppKit lacks:** automatic layout, bindings, nibs and CoreAnimation among other things. Affinity Photo has 507 nib files.

*Alternative, not taken:* AppKit in Swift under the four rules. Nothing would be written again, and Swift programs would keep it. But each rule is a crash for whoever forgets it.

*Alternative, not taken:* a common engine below, with a Swift interface for us and separate Objective-C classes for Mac programs. That is two AppKits to keep alike.

**Swift on FreeBSD is proven**, for the parts that stay in it. Otorongo runs there on both ISAs, and on AbyssBSD. One fault to know of: the ports' libdispatch spins on some timers, and AbyssBSD has a patch.

## The window server

### The protocol

The model for its rules is the window protocol of `Magi` (version 2, BSD-2-Clause, by the same owner), which came out of a study of what goes wrong elsewhere. Its transport is Plan 9's, and is replaced here by records on a UNIX socket.

**Kept from it:**

- **Size, scale and buffer change together,** as one numbered configuration, and each frame says which one it was drawn for. A resize is never an error.
- **The frame clock is the server's.** A client asks for a frame, and is told when the last one was really shown. A hidden window has a slow clock, and never none.
- **The server never waits for a client,** and no message stops the desktop.
- **Menus are data.** A program describes them, and the menu bar draws them and reports a choice.
- **Everything that a window's controls do, a message does too,** so that keys, menus and tests take one path.

**Added, because Mac programs are written for it:**

| Need | Seen in |
|---|---|
| Global coordinates: a window knows where it is, and may be put anywhere | AppKit's whole interface |
| Window levels, with a level above everything for a captured display | Pool of Radiance put its window at such a level when it was [run on macOS](../research/darwin-app-survey.md#running-them) |
| Moving the pointer, hiding it, and reading motion without position | `CGDisplayMoveCursorToPoint`, imported by two of the five games |
| Display modes, listed and "set" | Four of the five list them, and three set one. The server scales the window and leaves the display's mode alone, unless the user says otherwise |
| Sheets and child windows that move with their parent, as one | `NSWindow` |
| Shadows, shapes and opacity for each window | `NSWindow` |

A program that asks for a place gets it, unless no part of its title bar would remain reachable.

### Pixels

- **A client draws into buffers and passes them as descriptors.** The server shows them without a copy: composed, or by a plane of the display when one window covers all.
- **Mesa needs no window system for this.** Its Vulkan drivers export shared buffers (`VK_EXT_external_memory_dma_buf`, `VK_EXT_image_drm_format_modifier`), and for OpenGL there is GBM. So Mesa is built with no platform, and **not patched**. FreeBSD's packages of it bring in X11 and Wayland, so we build our own.
- **OpenGL programs draw to framebuffer 0** and call `flushBuffer`. `CGL` gives each view a GBM surface, whose front buffer goes to the server. *To be proven first*, in U0.
- **Ordering** uses sync files, passed beside the buffer ([09](09-accelerators.md#synchronisation)).
- **Without a GPU** the same path runs on shared memory and the CPU, for QEMU and the firmware's framebuffer.

**Frame timing is a known danger, and it can be met.** An older desktop composed a frame in 12 µs, and still missed 58 of 300 on a real display. No test against a simulated clock had shown it. Otorongo's server, also in Swift, missed 1 of 900 on an AMD card, and none of 1,024 while hostile clients flooded it. So the server's timing is measured on a real display from U1 on, before anything is built above it, and with the same hostile clients.

**A GPU can be reset under the server.** Otorongo's desktop first froze for good when that happened. The server must notice, and make its renderer and textures again.

### Input

- **The server alone reads `/dev/input`.** Programs get events, for the window that has the focus.
- **Keyboard layouts** are our own files. The same data answers `UCKeyTranslate`, which Mac games call. Dead keys come at once, input methods for East Asian text later, with room for them in the protocol from the start.
- **Focus is by click.** Nothing that the user did not do may take the keyboard.
- **Game controllers** go to programs directly, through IOKit's HID library and GameController on the Darwin side.

### Rights

A client sees its own windows and nothing else. These need a right, given by the session when it starts a program, or by the user:

| Right | Held by |
|---|---|
| See and arrange other programs' windows | Dock, accessibility tools |
| Read the screen | Screenshots, asked for each program |
| Send keys and mouse events to other programs | Accessibility tools, and what the user allows. Original Sin 2 posts mouse events, and to its own windows it may |
| Receive a key wherever the focus is | Search, and what the user allows |
| Hold a level above ordinary windows for good | Menu bar, dock |

A program from macOS that asks without the right gets the same refusal that macOS gives.

## The shell

### Menu bar

- **One bar, at the top**, for whichever program is in front. The order is Aqua's: system, application, File, Edit, Format, View, the program's own, Window, Help.
- **Every command is in it**, also those on toolbars. What cannot be used is dimmed, and stays.
- **Help searches the menus** and shows where the command is.
- **Status items give way to menus.** They never cover one. What does not fit goes behind one visible control.

### Dock

- **Each item has its name under it.** A program that runs has a bar, and the one in front another colour and a bold name, so the state does not hang on a dot, nor on colour alone.
- Programs left, folders and Trash right. Files can be dropped on both.

### Files

The rules are those that John Siracusa argued for against the Finder of Mac OS X, and that the Finder before it kept.

**A folder window is the folder.**

1. One folder has one window. Opening it again brings that window forward.
2. Place, size, view, scroll position and the places of icons are the folder's, and come back as they were.
3. It has no toolbar, no sidebar, no tabs and no Back. A folder opens in its own window.
4. An open folder's icon shows that it is open.
5. Nothing moves an icon but the user. *Clean up* is a command.
6. What happens to a file is seen in its window at once, whoever did it.

**A browser is not a folder.** It is another kind of window, and looks different at rest: a sidebar, columns, a path, tabs. There may be many. What is done to its view changes no folder's window. Each leads to the other: *Open folder window*, and *New browser* at the folder in front.

**⌘N makes a folder**, and ⌥⌘N a browser.

**Search results** are a third kind: live, and saved as a document that searches again when it is opened.

#### Where the state is kept

- **In one database for each user, not in the folders.** Otorongo writes it into extended attributes instead. Two users may arrange one folder differently, a read-only folder can be arranged, and nothing is left on other machines' disks. There is no `.DS_Store`.
- **A folder is known by its volume, file number and time of birth,** not by its path. So it may be renamed or moved, and keeps its window. The time tells apart a number that was used again.
- **An item in it is known by its name.** Many programs save by writing a new file and renaming it over the old one, which gives it a new number, and its icon must not move. A rename moves the entry, by the pair of events that `inotify` links.
- **Where a volume gives no lasting numbers**, as some network ones do, the path is used.
- An entry whose folder has been gone for some months is dropped.

#### Seeing changes

FreeBSD's `inotify` fits: one watch for each open folder, with names and linked renames. `kqueue` alone would need every file opened. When its queue overflows, the folder is read again. **Changes made by other machines on a network volume do not appear**, so those folders are read again when they come to the front, and at an interval.

### Settings

- **A grid of panes**, grouped and never reordered. Searching lights the panes that match, where they are.
- **A change works at once.** There is no Apply.
- **Settings are plain files with one owner each.** Mac programs reach theirs through `CFPreferences`, which are property lists, and so are ours. The two share the few that both must know: appearance, language, scroll direction.

### Search

One field finds commands, settings, programs and files, and shows for each where it lives. It indexes names first. Contents come later, and only for folders that the user chooses.

## Behaviour

These hold in our applications, and are AppKit's defaults for others. Apple's guidelines of 2008 decide what is not listed.

| Subject | Rule |
|---|---|
| **Buttons in a dialog** | The action is rightmost, with Cancel to its left. A destructive choice stands apart, by at least 24 points. Verbs, not Yes and No |
| **Keys** | Return presses the default button. Escape and ⌘-period cancel |
| **Sheets** | A question about one document is attached to it. Other documents stay usable |
| **Saving** | *Save* and *Save As* are always there. Between them, work is kept by itself, and *Browse versions* finds it |
| **Controls at rest** | What can be pressed looks raised, what can be typed in looks sunk, and what is inert is flat. Nothing is revealed only by pointing at it |
| **Scroll bars** | Always visible, wide enough to grab |
| **Toolbars** | Icons with labels |
| **Window controls** | Left, with their signs always showing. Zoom fits the window to its content |
| **Snapping and workspaces** | By key, menu or the screen's edge. Never by themselves |
| **Undo** | In files too: a move or a rename can be undone |

### Applications made for newer versions of macOS

Their layouts assume today's sizes of controls. So **the metrics are today's, and the drawing is ours**: a window laid out for macOS 14 fits. Newer requests, such as translucent panels, are accepted and drawn as opaque ones. Dark and light appearances are both real, and a program may ask for either.

### Look

- Light from above, gloss on what can be pressed, one accent colour for the front window and the default button. No translucency behind text.
- **All of it is in a theme**: colours, metrics, fonts, and the few materials. AppKit draws from it. No program holds a colour of its own for a control.
- **Contrast** is at least 4.5 to 1 for text, in both appearances. Colour is never the only sign.
- **Fonts** are open ones, with the widths of Apple's system fonts matched where layouts depend on them. The mockup uses Lexend.

### Accessibility

It is built with AppKit and not added: every control has a role, a name, a value and its actions. AppKit's accessibility interface reads the same tree, and so do our tests. Everything can be done from the keyboard. A screen reader is a later project on top of it.

## What Mac programs see

| They call | Behind it |
|---|---|
| `NSWindow`, `CGWindow…` | The protocol, by AppKit's client |
| `NSMenu` | The menus as data |
| `CGDirectDisplay` | The server's outputs. "Capturing" one gives a window at the highest level that covers it |
| `NSOpenGLContext`, `CGL` | Mesa's OpenGL, with its compatibility profile, on GBM |
| `CAMetalLayer`, `IOSurface` | Shared buffers. Metal itself is stage X6 of [16](16-darwin-contract.md#stages) |
| `CVDisplayLink` | The frame clock |
| `NSPasteboard`, drag and drop | One clipboard for all, held by the server as types and promises |
| Apple Events | At least those for opening. AppKit's launch arrives by one, and DOSBox runs wholly inside what follows |
| `NSWorkspace`, Launch Services | The shell's table of programs and the types they open |

The dock, the file manager and search treat an `.app` of either kind alike.

## What the kernel must have

| What | State | Needed |
|---|---|---|
| Displays, planes, atomic commits, shared buffers, sync files | [09](09-accelerators.md), G1 and G2 | As designed |
| **`inotify`** | In M4 of the [roadmap](../roadmap.md#m4-multi-user), designed with `kqueue` | By U4. Both are queues of events, with registration racing against an object's end |
| **`/dev/input` and HID** | H1 and H2 of the [roadmap](../roadmap.md#track-h-input-and-sound) | Keyboard and pointer by G1, for QEMU's virtio devices. HID with controllers before X5. AbyssBSD has built both to FreeBSD's interface, and its `docs/devices/usb-input-vt.md` is a design to start from |
| **Sound** | H3 | FreeBSD's `/dev/dsp`, before X5. CoreAudio's library is built on it. AbyssBSD's `docs/devices/audio.md` has one engine in the kernel, with that face and a second for low latency, and no sound server |
| Descriptors passed between programs of both contracts | [16](16-darwin-contract.md) | X1 |
| Priority for the thread that shows frames | [05](05-execution.md) | Real-time priority for a process that the session names |

## Stages

Track **U** of the [roadmap](../roadmap.md#track-u-the-desktop). U0 to U3 run on stock FreeBSD, and need nothing of KaneBSD.

| # | Work | Needs | Exit test |
|---|---|---|---|
| U0 | ⚗ Two trials. OpenGL and Vulkan drawn by an unpatched Mesa into buffers that a second process shows. One of Otorongo's controls written in Objective-C, on `libobjc2` and GNUstep's Foundation, drawing through the Swift CoreGraphics, and subclassed by a program | — | Both work on stock FreeBSD, or this design changes |
| U1 | Window server, protocol, input, a test client. AppKit in Objective-C, as much of it as the text editor needs, on that server | U0 | On a real display: no frame missed in an hour that was handed over in time. The protocol's tests pass, and Otorongo's text editor runs |
| U2 | Our theme. Menu bar and dock. Today's metrics, two appearances, high resolution | U1 | The text editor is pleasant to use for a day |
| U3 | Folder windows and browser, settings, search | U2 | [The rules for folders](#files) hold as tests, also while a script changes the folder |
| U4 | The same desktop on KaneBSD | U3, G2, H1, `inotify` | U1's and U3's tests pass there |
| U5 | AppKit built for Darwin, on our runtime and Foundation | U2, X3 | Stage X4's |

*Recommended:* do U0 soon. It is small, and the rest stands on it.

## Verification

- **The protocol** has a test client that plays both sides, and a fuzzer. The server treats every client as hostile.
- **Drawing** is compared with stored pictures, at two scales and in both appearances.
- **Folders** are tested by a script that renames, replaces and deletes behind the file manager's back.
- **Behaviour** is compared with macOS where a program can see it: the order of AppKit's calls and events, for one program on both.
- **Timing** is measured on hardware only.

## Sources, and their licences

| Source | Use |
|---|---|
| `Magi`, BSD-2-Clause | The protocol's rules and tests, the theme's structure |
| [`Otorongo`](https://github.com/JamesKane/Otorongo), BSD-2-Clause | The kits, shell, applications and services, as [listed](#one-appkit-built-twice). Its `LICENSES.md` names what it links |
| `AbyssBSD`, BSD-2-Clause | Its designs for input, sound and macOS programs. Its desktop `Scoria` is set aside there, and is built on Wayland |
| cairo, pixman | Otorongo's CoreGraphics draws with them, in three files. They are used under MPL and MIT. A renderer on the GPU may replace them later |
| Mesa, libdrm | As they are. MIT for the most part |
| FreeType and HarfBuzz | For text, as Otorongo does. Both have permissive licences. fontconfig and libxkbcommon are replaced by our own |
| Apple's guidelines, 1992 and 2008; Siracusa's articles | Read for behaviour. No text or picture is copied |
| libobjc2, MIT | The Objective-C runtime on FreeBSD, linked |
| GNUstep's Foundation, LGPL | Linked dynamically, on FreeBSD. Its sources are not read ([charter](../charter.md)) |

## What the kernel keeps promising

**The kernel's promise does not change.** FreeBSD's packages, X11 and Wayland among them, still run on KaneBSD for whoever installs them, because the charter says so. They are only no part of this desktop.

## Open questions

- What is the desktop called, and is it a part of Otorongo's repository or one beside it that uses Otorongo's kits?
- Do applications survive a failure of the window server? The protocol could let them connect again and send their windows anew. That is cheap now and dear later.
- Do the Mac Pro's older Radeons export buffers in the way that U0 assumes?
- Is a folder's window shared between two sessions of one user, on two displays or from afar?
- Does a folder window open where its icon is, the first time, or in a free place?
- Is Chromium, with a back end for our protocol, [the browser to use](../research/darwin-app-survey.md#a-browser-by-another-way), and Brave from macOS a test? If so, is that back end part of U3, or a project after it?
