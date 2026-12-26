#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause
"""Lists what macOS applications import from outside of their own bundles.

    python3 -I scan.py ARCH [--skip=FILE]... NAME=PATH... > imports-ARCH.tsv

Runs on a Mac with Xcode's tools. It only reads the applications.
`--skip` leaves out a file or a folder by its name, such as an updater. One line for each
library and symbol, and one column for each application: `x` is an import, `w` is a weak
one, `-` is none. A summary goes to the standard error. It counts each symbol once, also
when two applications take it from different libraries.
"""
import os
import re
import subprocess
import sys

MAGIC = {b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe", b"\xca\xfe\xba\xbe", b"\xca\xfe\xba\xbf"}
IMPORT = re.compile(r"\s*\(undefined(?: \[[^\]]*\])?\) (weak )?(?:private )?external (\S+)(?: \(from ([^)]+)\))?")


def run(*command):
    return subprocess.run(command, capture_output=True, text=True, errors="replace").stdout


def programs(root, skip):
    """Every Mach-O file below `root`, with its architectures."""
    for directory, folders, names in os.walk(root):
        folders[:] = [name for name in folders if name not in skip]
        for name in names:
            if name in skip:
                continue
            path = os.path.join(directory, name)
            if os.path.islink(path):
                continue
            try:
                with open(path, "rb") as file:
                    magic = file.read(4)
            except OSError:
                continue
            if magic in MAGIC and (archs := run("lipo", "-archs", path).split()):
                yield path, archs


def imports(root, arch, skip):
    """The imports of a bundle, as {(library, symbol): is_weak}, and its count of files."""
    files = list(programs(root, skip))
    own = {os.path.basename(path) for path, _ in files}
    own |= {name.removesuffix(".dylib") for name in own}
    # A versioned name is cut short in a list of imports: `libvips-cpp.8.17` is `libvips-cpp.8.17.3.dylib`.
    ours = lambda library: library in own or "." in library and any(name.startswith(library + ".") for name in own)
    found, count, exported = {}, 0, set()
    for path, archs in files:
        if arch not in archs:
            continue
        count += 1
        for line in run("nm", "-arch", arch, "-m", "-u", path).splitlines():
            if (match := IMPORT.match(line)) and not (match[3] and ours(os.path.basename(match[3]))):
                key = (match[3] or "?", match[2])
                found[key] = found.get(key, True) and bool(match[1])
        exported.update(run("nm", "-arch", arch, "-g", "-U", "-j", path).split())
    # A plug-in may take a symbol from whoever has it (`?`), and that is mostly its own program.
    return {key: weak for key, weak in found.items() if key[0] != "?" or key[1] not in exported}, count


def symbols(found):
    return {symbol for _, symbol in found}


def main():
    arch, *pairs = sys.argv[1:]
    skip = {pair.removeprefix("--skip=") for pair in pairs if pair.startswith("--skip=")}
    apps = {}
    for pair in pairs:
        if pair.startswith("--skip="):
            continue
        name, _, path = pair.partition("=")
        apps[name], count = imports(path, arch, skip)
        print(f"{name}: {count} files, {len(symbols(apps[name]))} symbols", file=sys.stderr)
        if not count:
            del apps[name]
    print("library", "symbol", *apps, sep="\t")
    for key in sorted(set().union(*apps.values())):
        print(*key, *("-" if key not in a else "w" if a[key] else "x" for a in apps.values()), sep="\t")
    seen = set()
    for name, found in apps.items():
        print(f"{name}: {len(symbols(found) - seen)} new", file=sys.stderr)
        seen |= symbols(found)
    shared = set.intersection(*map(symbols, apps.values()))
    print(f"together {len(seen)}, in all {len(shared)}", file=sys.stderr)


main()
