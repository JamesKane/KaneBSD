#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
# Records what stock's signal frames are like again, for contract/program/Tests. Run from the
# source tree, with stock built and while no tests run.
set -e
mkdir -p build/tmp/oracle
for isa in amd64 arm64 riscv64; do
    case $isa in
    amd64) target="--target=x86_64-unknown-freebsd15.0" ;;
    arm64) target="--target=aarch64-unknown-freebsd15.0" ;;
    riscv64) target="--target=riscv64-unknown-freebsd15.0 -march=rv64gc -mabi=lp64d" ;;
    esac
    clang $target --sysroot="$PWD/build/freebsd/oracle/$isa/root/" -fuse-ld=lld -static -O1 -Wall \
        -o build/tmp/oracle/signals tests/oracle/signals.c
    {
        echo 'mount -t tmpfs tmpfs /mnt'
        echo 'b64decode -r > /mnt/record <<"END"'
        base64 build/tmp/oracle/signals
        echo 'END'
        echo 'chmod 755 /mnt/record && cd /mnt && /mnt/record'
    } > build/tmp/oracle/script
    ./kb oracle build/tmp/oracle/script $isa > build/tmp/oracle/out
    # The script's own lines.
    sed -n "/^== $isa, stock/,\$p" build/tmp/oracle/out | grep '^F ' > contract/program/Tests/SignalFrameTests/stock-$isa.txt
    tail -1 contract/program/Tests/SignalFrameTests/stock-$isa.txt | grep -qx 'F end'
done
