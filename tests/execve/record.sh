#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
# Records what the probe writes on stock FreeBSD. Run from the source tree, with stock built
# and while no tests run. With the argument "signal" it prints the signal code too, and the
# transcripts stay as they are.
set -e
mkdir -p build/tmp/probe
for isa in amd64 arm64 riscv64; do
    ./kb build $isa > build/tmp/probe/build-$isa.log
    {
        # At /mnt/probe, where our kernel's test puts it: the root is read-only.
        echo 'mount -t tmpfs tmpfs /mnt && b64decode -r > /mnt/probe <<"END"'
        base64 build/$isa/image/probe.elf
        echo 'END'
        echo 'chmod 755 /mnt/probe'
        echo "env -i A=1 /mnt/probe ${1:-x} > /mnt/out"
        echo 'status=$?'
        echo 'cat /mnt/out'
        echo 'echo "exit $status"'
    } > build/tmp/probe/script-$isa
    ./kb oracle build/tmp/probe/script-$isa $isa > build/tmp/probe/out-$isa
    sed -n "/^== $isa, stock/,\$p" build/tmp/probe/out-$isa | sed 1d > build/tmp/probe/transcript-$isa.txt
    if [ -z "$1" ]; then
        cp build/tmp/probe/transcript-$isa.txt tests/execve/transcript-$isa.txt
        grep -qx 'exit 3' tests/execve/transcript-$isa.txt
    fi
done
