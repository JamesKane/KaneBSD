# Compiler probes

Each file states one fact about the pinned compiler that the designs depend on ([01](../../docs/design/01-types.md)). `./kb probe` compiles every probe for three ISAs, at `-Onone` and `-Osize`, with the kernel's own flags, and checks the fact. When a probe fails after a toolchain change, the fact has changed. Read what depends on it before editing the probe.

A probe that expects a refusal is a limit we work around. Its failure is usually good news.

Some probes import the kernel's own `KernelFoundation`, and show what the compiler refuses to do with its types.

Most facts come from the guide in `../rust-to-swift-idioms`. The probes are written for this project.

## Directives

Comments at the start of a line:

| Directive | Meaning |
|---|---|
| `// claim: <text>` | The fact. Required |
| `// expect: compiles` | The default |
| `// expect: error <text>` | The compiler refuses it, and says this |
| `// expect: crash` | The compiler itself crashes |
| `// symbol: <name>` | The object defines this symbol, or refers to it |
| `// asm: <function> <text>` | This text is in the function's disassembly. `*` stands for any function |
| `// no-asm: <function> <text>` | It is not |

Any of them can be limited: `// asm[riscv64,-Osize]: bump amoadd.d`. An `expect` that is limited overrides the general one. The disassembly includes relocations, so the name of a called function can be searched for. In it, runs of white space count as one space.

Every object holds Swift's whole reference-counting runtime, used or not. So that code of ours does not use it is shown with `no-asm` on our function, and never by a missing symbol.
