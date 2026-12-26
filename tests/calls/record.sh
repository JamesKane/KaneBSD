#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
# Records what the call tests' program writes on stock FreeBSD. Run from the source tree,
# with stock built and while no tests run.
set -e
mkdir -p build/tmp/calls
for isa in amd64 arm64 riscv64; do
    # The same file that our kernel's test carries.
    ./kb build $isa > build/tmp/calls/build-$isa.log
    {
        echo 'umask 022'
        echo 'mount -t tmpfs tmpfs /mnt && cd /mnt'
        echo 'b64decode -r > calls <<"END"'
        base64 build/$isa/image/calls.elf
        echo 'END'
        cat <<"END"
chmod 755 calls
printf 0123456789abcdef > in
: > w
mkfifo f1 f2
exec 3<in 4>w 5<w
exec 6<>f1
exec 7>f1
exec 6>&-
exec 8<>f2
exec 9>f2
trap '' PIPE SYS XFSZ
ulimit -f 64
./calls > out
status=$?
cat out out.2 out.3 out.4
echo "exit $status"
END
    } > build/tmp/calls/script-$isa
    ./kb oracle build/tmp/calls/script-$isa $isa > build/tmp/calls/out-$isa
    # Without what stock's kernel says on the console about the program.
    sed -n "/^== $isa, stock/,\$p" build/tmp/calls/out-$isa | sed '1d; /^pid [0-9]* (calls): /d' \
        > tests/calls/transcript-$isa.txt
    grep -qx 'exit 3' tests/calls/transcript-$isa.txt
done
