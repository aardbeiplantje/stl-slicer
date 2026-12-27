# stl-strength core (PLAN M12): builds tools/strength_test.c against src/strength.c
# and runs it. Its checks: patch test, beam theory, convergence, refusals, colour render.
use v5.36;
use strict;
use warnings;
use Test::More;
use File::Temp ();
use FindBin ();

my $root = "$FindBin::Bin/..";
my $dir  = File::Temp::tempdir(CLEANUP => 1, TMPDIR => 1);
my $bin  = "$dir/strength_test";
my $cc   = "gcc -O2 -std=c99 -D_DEFAULT_SOURCE -Wall -Wextra -Werror -o $bin "
         . "$root/tools/strength_test.c $root/src/strength.c -lm -pthread 2>&1";
my $built = `$cc`;
is($?, 0, 'strength_test builds with the strict flags') or diag $built;
SKIP: {
    skip 'no test binary', 1 unless -x $bin;
    my $out = `$bin 2>&1`;
    is($?, 0, 'every strength check passes') or diag $out;
    like($out, qr/^1\.\.25$/m, "the 25 checks ran");
}
done_testing;
