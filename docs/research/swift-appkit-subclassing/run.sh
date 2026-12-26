#!/bin/sh
# SPDX-License-Identifier: BSD-2-Clause
# Builds the framework in each way, and one program in Objective-C and one in Swift against it. Runs on a Mac.
cd "$(dirname "$0")" || exit 1
swiftc=${SWIFTC:-xcrun swiftc}
out=$(mktemp -d) || exit 1
want='mine+control+base | 1 own 2 | [1, 2, 3] /kit 42.0 7 | mine+control+base flipped=true | control mine'
trap 'rm -rf "$out"' EXIT
for rule in KEPT NOT_DYNAMIC INLINE_FIELD INTERNAL_OVERRIDE METATYPE; do
    for evolution in "" -enable-library-evolution; do
        for optimise in "-Onone" "-O -wmo"; do
            # shellcheck disable=SC2086 # The options are words.
            $swiftc -D $rule $evolution $optimise -swift-version 5 -parse-as-library -module-name Kit \
                -emit-library -o "$out/libKit.dylib" Kit.swift \
                -Xlinker -install_name -Xlinker "$out/libKit.dylib" || exit 1
            xcrun clang -fobjc-arc -Iinclude program.m -framework Foundation -L"$out" -lKit -o "$out/objc" || exit 1
            $swiftc -I include program.swift -L"$out" -o "$out/swift" || exit 1
            for program in objc swift; do
                got=$("$out/$program" 2>/dev/null)
                [ "$got" = "$want" ] && result=works || result=FAILS
                echo "$rule ${evolution:-no-evolution} $optimise $program: $result"
            done
        done
    done
done
