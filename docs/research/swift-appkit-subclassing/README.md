# Can a Mac program subclass an AppKit written in Swift?

**Not the way taken:** AppKit will be in [Objective-C](../objc-appkit/README.md), which needs none of these rules.

*Test of 2026-12-25, for [the desktop](../../design/17-desktop.md#one-appkit-built-twice). Run on macOS 27.2.1 on Apple silicon with Swift 6.4.4, and before that with 6.4.0.*

**Yes, if the framework keeps four rules.** Programs for macOS subclass AppKit's classes, and see them as Objective-C's. If ours are written in Swift, three things must still hold: the framework's own calls reach the program's overrides, `super` works, and the program's own fields do not overlap ours.

`Kit.swift` is a small framework. `program.m` and `program.swift` each subclass its second class, against a plain Objective-C header. `run.sh` builds them in every way and compares what they print.

| | Objective-C program | Swift program |
|---|---|---|
| All rules kept | Works | Works |
| Overridable members are not `dynamic` | Crashes | Crashes |
| A stored field has a size that another library decides | Crashes | Crashes |
| An internal method that the framework overrides itself is not `dynamic` | Crashes | Crashes |
| The framework reaches a class member by `type(of: self)` | Crashes without optimisation | Works |

Apart from the last row, each result is the same with and without optimisation. All are the same with and without library evolution.

## The rules

1. **Every member that a program may override is `dynamic`.** Without it, Swift calls through a table of its own, which a subclass made by Objective-C does not have. `@objcMembers` does not bring it. The same goes for an internal method that one of the framework's own classes overrides, although no program sees it.
2. **Every other member of such a class is `final` or private.** A public one that is neither goes through the same table. A plain stored property is enough to fail.
3. **No stored field of a type whose size another library decides,** such as Foundation's `URL`. The class's true size is then set when Swift first uses it. Objective-C can lay out the subclass before that, and the fields overlap. Such a value goes into a small object of its own.
4. **No class member or initializer is reached through `type(of:)`.** Swift takes the result for a class of its own. Going by way of `NSObject.Type` works, for an initializer.

Swift accepts `open dynamic` with its bridge to Objective-C switched off, so one source can serve both. That was only type-checked, and not run on FreeBSD.

## What this does not show

It ran on Apple's Objective-C runtime, and ours must behave the same. It has no protocols, categories, key-value observing, archives or nibs.
