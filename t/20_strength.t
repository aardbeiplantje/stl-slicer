# stl-strength core (PLAN M12): builds tools/strength_test.c against every src/*.c (the engine, the
# same files libstlslice is made of) and runs it. Its checks: patch test, beam theory, convergence,
# refusals, colour render, voxelising, pieces, marks, views, thread-count determinism.
use v5.36;
use strict;
use warnings;
use Test::More;
use File::Temp ();
use FindBin ();

my $root = "$FindBin::Bin/..";
my $dir  = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
my $bin  = "$dir/strength_test";
my @src  = sort glob("$root/src/*.c");
my $cc   = "gcc -O2 -std=c99 -D_DEFAULT_SOURCE -ffp-contract=off -Wall -Wextra -Werror -o $bin "
         . "$root/tools/strength_test.c @src -lm -pthread 2>&1";
my $built = `$cc`;
is($?, 0, 'strength_test builds with the strict flags') or diag $built;
SKIP: {
    skip 'no test binary', 1 unless -x $bin;
    my $out = `$bin 2>&1`;
    is($?, 0, 'every strength check passes') or diag $out;
    like($out, qr/^1\.\.56$/m, "the 56 checks ran");
}
done_testing;
