#!/bin/sh
# robustness: tools/fuzz.c built with AddressSanitizer and UBSan, run on broken STLs.
#   tools/fuzz.sh WORKDIR [ROUNDS] [START]
# a failing round prints the sanitizer report; the case that failed is WORKDIR/case.stl
set -eu
work=$1; rounds=${2:-2000}; start=${3:-0}
cd "$(dirname "$0")/.."
mkdir -p "$work"
SRC=$(perl -ne 'print join(" ", map { "src/$_.c" } split) if s/^my \@SRC = qw\((.*)\);/$1/' Makefile.PL)
gcc -O1 -g -std=c99 -D_DEFAULT_SOURCE -pthread -ffp-contract=off -Wall -Wextra -Werror \
    -fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer \
    -o "$work/fuzz" tools/fuzz.c $SRC -lm
perl -Ilib -It/lib -MTestSTL=box_tris,sphere_tris,write_stl -e 'write_stl($ARGV[0], box_tris(0,0,0,10,10,4), sphere_tris(5,5,8,3,24,12))' "$work/seed.stl"
ASAN_OPTIONS=detect_leaks=1:abort_on_error=1 UBSAN_OPTIONS=print_stacktrace=1:halt_on_error=1 \
    "$work/fuzz" "$work/seed.stl" "$work" "$rounds" "$start"
