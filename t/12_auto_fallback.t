use v5.36;
use Test::More;
use lib 'blib/lib', 'blib/arch', 'lib', 't/lib';
use File::Path qw(make_path remove_tree);
use TestSTL qw(box_tris write_stl);
use STLSlicer::Job;
use STLSlicer::Prepare;
use STLSlicer::Profile;

# orient auto with supports auto: when supports cannot fix the first choice, the plan moves on to the next
# candidate that keeps the cosmetic sides up, and says so; when none is fixed, it plans the first one and reports it
$ENV{STL2GOO_PROFILES} //= 'profiles';
$ENV{SOURCE_DATE_EPOCH} = 1766400000;
my $T = 't/tmp12'; remove_tree($T); make_path("$T/slices");
write_stl("$T/mushroom.stl", box_tris(8, 8, 0, 12, 12, 8), box_tris(0, 0, 8, 20, 20, 10));
my $P = STLSlicer::Profile->new->params('elegoo-saturn-4', 'default', 0.03);
my $J = STLSlicer::Job::inspect(parts => [{ stl => "$T/mushroom.stl" }], name => 'm', dir => "$T/slices", params => $P,
                                printer => 'elegoo-saturn-4', resin => 'default', created => '2026-01-01T00:00:00Z')->{job};

my $real = \&STLSlicer::Prepare::part;
my (@seen, %fail);
{
    no warnings 'redefine';
    *STLSlicer::Prepare::part = sub ($stl, $j, @r) {
        push @seen, $j->{id};
        my $s = $real->($stl, $j, @r);
        if ($s && $fail{ $j->{id} }) { $s->{clean} = 0; $s->{check}{flags}{needs_supports} = 1 }
        return $s;
    };
}
my $plan = sub (%c) { STLSlicer::Job::plan(job => $J, params => $P, choices => { supports => 'auto', parts => [{ orient => 'auto', %c }] }) };

@seen = (); %fail = ();
my $p = $plan->(cosmetic => ['+z']);
my $first = $seen[0];
ok $p->{clean}, 'baseline plan is clean' or diag explain $p->{problems};
is scalar @seen, 1, '... after one try';
ok !$p->{placed}[0]{orient_skipped}, '... nothing skipped';

@seen = (); %fail = ($first => 1);
$p = $plan->(cosmetic => ['+z']);
ok $p->{clean}, 'first choice not fixed: the next one is clean' or diag explain $p->{problems};
isnt $p->{placed}[0]{orient}, $first, '... in another orientation';
is $seen[0], $first, '... the first one was tried first';
is_deeply [map { $_->{orient} } @{ $p->{placed}[0]{orient_skipped} }], [$first], '... and is listed as skipped';
is_deeply $p->{placed}[0]{orient_skipped}[0]{left}, ['needs supports'], '... with what was left';
my $html = do { open my $f, '<:raw', "$J/report.html" or die; local $/; <$f> };
like $html, qr/Orientation \Q$first\E was tried first but supports did not fix it/, 'the report says so';
my $cand = STLSlicer::Orient::analyse("$T/mushroom.stl", $P)->{candidates};
my @down = map { STLSlicer::Orient::cosmetic_down($_, STLSlicer::Orient::cosmetic_dirs(['+z'])) ? $_->{id} : () } @$cand;
ok !(grep { $_ eq $p->{placed}[0]{orient} } @down), 'the next one keeps +z up';

@seen = (); %fail = map { ($_->{id} => 1) } @$cand;
$p = $plan->(cosmetic => ['+z']);
ok !$p->{clean}, 'none fixed: not clean';
is $p->{placed}[0]{orient}, $first, '... the first choice is planned again';
like join("\n", @{ $p->{problems} }), qr/did not fix it/, '... and its problem is reported';
my %n; $n{$_}++ for @seen;
ok !(grep { $_ > 2 } values %n), 'each candidate tried at most twice (no loop)';

@seen = (); %fail = ($first => 1);
$p = STLSlicer::Job::plan(job => $J, params => $P, choices => { supports => 'auto', parts => [{ orient => $first, cosmetic => ['+z'] }] });
ok !$p->{clean}, 'an explicit orientation is not changed';
is_deeply \@seen, [$first], '... and only it is tried';

remove_tree($T);
done_testing;
