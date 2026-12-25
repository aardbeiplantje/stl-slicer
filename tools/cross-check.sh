#!/bin/sh
# M10: build the engine for x86_64 (host) and aarch64 (cross, run under qemu-user),
# run tools/golden on each STL given, and compare what the two produce byte for byte.
#   tools/cross-check.sh WORKDIR a.stl [b.stl ...]
# needs gcc-aarch64-linux-gnu, libc6-dev-arm64-cross and qemu-user (qemu-aarch64)
set -eu
work=$1; shift
cd "$(dirname "$0")/.."
FLAGS='-O2 -std=c99 -D_DEFAULT_SOURCE -pthread -ffp-contract=off -Wall -Wextra -Werror'
SRC=$(perl -ne 'print join(" ", map { "src/$_.c" } split) if s/^my \@SRC = qw\((.*)\);/$1/' Makefile.PL)
mkdir -p "$work/x86_64" "$work/aarch64"
gcc $FLAGS -o "$work/x86_64/golden" tools/golden.c $SRC -lm
aarch64-linux-gnu-gcc $FLAGS -static -o "$work/aarch64/golden" tools/golden.c $SRC -lm
rc=0
for stl in "$@"; do
    n=$(basename "$stl" .stl | tr -c 'A-Za-z0-9_.\n-' '_')
    for a in x86_64 aarch64; do
        mkdir -p "$work/$a/$n"
        if [ $a = aarch64 ]; then qemu-aarch64 "$work/$a/golden" "$stl" "$work/$a/$n"; else "$work/$a/golden" "$stl" "$work/$a/$n"; fi
    done
    for f in numbers.txt part.goo supported.stl supported.goo; do
        if cmp -s "$work/x86_64/$n/$f" "$work/aarch64/$n/$f"; then echo "same      $n/$f"; else echo "DIFFERENT $n/$f"; rc=1; fi
    done
done
exit $rc
