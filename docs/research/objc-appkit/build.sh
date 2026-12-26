#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
# Builds the trial in $1, with libobjc2's library in $2. Further arguments go to clang, such as
# --target=x86_64-unknown-freebsd15.0 --sysroot=<root>. Without any, it also runs it.
set -e
out=$1 lib=$2
shift 2
cd "$(dirname "$0")"
want='mine+control+base | 1 own 2 | [1, 2, 3] /kit 42.0 7 | mine+control+base flipped=true | control mine | mine+control+base'
for level in -O0 -O2; do
    for arc in -fno-objc-arc -fobjc-arc; do
        here=$out/program$level$arc
        mkdir -p "$here/v1" "$here/v2"
        cc="clang -fobjc-runtime=gnustep-2.0 -fuse-ld=lld -Wno-objc-root-class $level"
        $cc "$@" -fPIC -shared Kit.m -o "$here/v1/libKit.so" -L"$lib" -lobjc
        $cc "$@" -fPIC -shared -DNEWER Kit.m -o "$here/v2/libKit.so" -L"$lib" -lobjc
        # The program is built once, against the first release.
        $cc "$@" $arc program.m -o "$here/program" -L"$here/v1" -lKit -L"$lib" -lobjc
        [ $# = 0 ] || continue
        for release in v1 v2; do
            got=$(LD_LIBRARY_PATH=$lib:$here/$release "$here/program")
            [ "$got" = "$want" ] || { echo "$level $arc $release: $got"; exit 1; }
            echo "$level $arc $release: works"
        done
    done
done
