#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
# Records stock's line discipline again, for services/terminal/Tests. Run from the source
# tree, with stock built and while no tests run.
set -e
mkdir -p build/tmp/oracle
clang --target=x86_64-unknown-freebsd15.0 --sysroot="$PWD/build/freebsd/oracle/amd64/root/" -fuse-ld=lld -O1 -Wall \
    -o build/tmp/oracle/record tests/oracle/terminal.c
{
    echo 'mount -t tmpfs tmpfs /mnt'
    echo 'b64decode -r > /mnt/record <<"END"'
    base64 build/tmp/oracle/record
    echo 'END'
    echo 'chmod 755 /mnt/record && /mnt/record'
} > build/tmp/oracle/script
./kb oracle build/tmp/oracle/script amd64 > build/tmp/oracle/out
# The script's own lines.
sed -n '/^== amd64, stock/,$p' build/tmp/oracle/out | grep -E '^(C|S|I|W|w|R|E|F|X|Z|T)( |$)' > services/terminal/Tests/transcript.txt
tail -1 services/terminal/Tests/transcript.txt | grep -qx T
