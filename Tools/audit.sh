#!/bin/zsh
# Compiles every module as Embedded Swift with strict memory safety and warnings as errors,
# and checks that none of them says `unsafe`. Usage: Tools/audit.sh [path to swiftc]
set -e
root=${0:A:h:h}
swiftc=${1:-swiftc}
out=$(mktemp -d)
trap "rm -rf '$out'" EXIT
export SDKROOT=${SDKROOT:-$(xcrun --show-sdk-path)}
flags=(-O -wmo -package-name swift_media -parse-as-library -swift-version 6 -enable-experimental-feature Embedded
       -enable-experimental-feature Lifetimes -enable-experimental-feature SafeInteropWrappers -strict-memory-safety -warnings-as-errors -I $out -I $root/.build/checkouts/swift-parallel/Sources/CParallel -I $root/.build/checkouts/swift-sync/Sources/CSync/include)
targets=(Sync SIMDKit Parallel MediaBits Movies Sound Film)
failed=0
for m in $targets; do
    sources=($root/Sources/$m(N) $root/Packages/*/Sources/$m(N) $root/.build/checkouts/*/Sources/$m(N))
    # What swift-sync is made of, and nobody else may use. It has an audit of its own.
    special=(); [[ $m == Sync ]] && special=(-Xfrontend -target-cpu -Xfrontend apple-m1 -enable-upcoming-feature InternalImportsByDefault
        -enable-experimental-feature RawLayout -enable-experimental-feature StaticExclusiveOnly -enable-experimental-feature BuiltinModule -enable-experimental-feature Extern)
    if $swiftc $flags $special -module-name $m -emit-module -emit-module-path $out/$m.swiftmodule \
        -emit-object -o $out/$m.o $sources[1]/**/*.swift 2> $out/log; then
        print "$m: ok ($(stat -f %z $out/$m.o) bytes)"
    else
        print "$m: FAILED"; grep -E "error:|warning:|Stack dump" -A3 $out/log | head -40 || tail -20 $out/log; failed=1
    fi
    # Comments may use the word.
    if [[ $m != Sync ]] && sed 's,//.*,,' $sources[1]/**/*.swift | grep -nE '(^|[^a-zA-Z])(unsafe|@safe|@unchecked)([^a-zA-Z]|$)|Unsafe[A-Z][a-zA-Z]*Pointer'; then
        print "$m: contains unsafe code"; failed=1
    fi
done
exit $failed
