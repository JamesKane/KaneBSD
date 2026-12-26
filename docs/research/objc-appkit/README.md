# AppKit in Objective-C: does it work on FreeBSD?

**Yes.** Tested on 2026-12-25 with a small framework of three classes, `Kit.m`, and a program that subclasses it, `program.m`. The runtime is [libobjc2](https://github.com/gnustep/libobjc2) (MIT), commit `82affec`.

The framework is written without a rule in mind. It does what [the same test in Swift](../swift-appkit-subclassing/README.md) needed four rules for: plain methods, fields of any size, an internal hook that it overrides itself, and a class method reached through the object.

| Tried | Result |
|---|---|
| A program's subclass of a subclass: overrides, `super`, fields of its own, a class method, a category | Works |
| A later release of the framework, with other fields in other places, under the **same** program | Works |
| Each of these at `-O0` and `-O2`, the program with and without automatic reference counting | Works: 8 runs on Linux, and 8 on stock FreeBSD (16.0-CURRENT, amd64, in QEMU) |
| libobjc2's own tests, on Linux | 204 of 204 pass |
| Both sources compiled to Mach-O, for arm64 and x86_64 | Compile. Not linked, and not run |
| Swift that uses the framework, off a Mac | **Refused by the compiler**: "Objective-C interoperability is disabled" |

**Not shown:** arm64 FreeBSD; exceptions, blocks and `@synchronized` on FreeBSD; a real Foundation; anything on Apple's own runtime, which has another binary interface than libobjc2.

**To link libobjc2 for FreeBSD** from another system, give it the C++ library by name (`-lc++ -lcxxrt`): its build links with the C compiler. Without them it links, and no program starts.

Run it with `sh build.sh <directory for the results> <directory of libobjc.so>`.
