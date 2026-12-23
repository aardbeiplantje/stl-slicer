use v5.36;
use Test::More;
use lib 'blib/lib', 'blib/arch', 'lib', 't/lib';
use File::Path qw(make_path remove_tree);
use TestSTL qw(box_tris write_stl);
use STLSlicer;
use STLSlicer::Job;
use STLSlicer::Profile;

# M11: proposals change the model, so only for the user's own design and only when accepted; v0 has one, a vent
# hole at the floor of a suction cup
$ENV{STL2GOO_PROFILES} = 'profiles';
$ENV{SOURCE_DATE_EPOCH} = 1766400000;
my $T = 't/tmp14'; remove_tree($T); make_path("$T/slices");
# an open cup on the plate: 16 x 16 mm of air open only toward the vat while it prints
write_stl("$T/cup.stl", box_tris(0, 0, 0, 20, 20, 2), box_tris(0, 0, 0, 2, 20, 12), box_tris(18, 0, 0, 20, 20, 12),
          box_tris(0, 0, 0, 20, 2, 12), box_tris(0, 18, 0, 20, 20, 12));

# the engine: cups mode cuts one hole at the cup's floor, off the sides it is told to avoid
my $r = STLSlicer::_prepare("$T/cup.stl", undef, { drains => {} }, {}, undef);
is scalar @{ $r->{cuts} }, 0, 'open cup: no drain holes (nothing is closed)';
cmp_ok $r->{check}{max_cup_mm2}, '>', 200, "... but a suction cup of $r->{check}{max_cup_mm2} mm2";
$r = STLSlicer::_prepare("$T/cup.stl", undef, { drains => { cups => 1 } }, {}, undef);
is $r->{drains}{cups}, 1, 'cups mode: one cup';
is scalar @{ $r->{cuts} }, 1, '... one hole';
is_deeply $r->{drains}{cup_cut}, [1], '... marked as a cup vent';
my $c = $r->{cuts}[0];
ok abs($c->[2] - $c->[5]) < 1e-9 && $c->[2] < 4, '... sideways, at the floor';
is $r->{check}{max_cup_mm2}, 0, '... and the cup is gone';
my $side = $c->[3] > $c->[0] ? [1, 0, 0] : $c->[3] < $c->[0] ? [-1, 0, 0] : $c->[4] > $c->[1] ? [0, 1, 0] : [0, -1, 0];
$r = STLSlicer::_prepare("$T/cup.stl", undef, { drains => { cups => 1, avoid => [$side] } }, {}, undef);
my $c2 = $r->{cuts}[0];
my @d2 = map { $c2->[3 + $_] - $c2->[$_] } 0 .. 2;
ok $d2[0] * $side->[0] + $d2[1] * $side->[1] <= 0, '... with that side avoided, it goes another way';
is $r->{check}{max_cup_mm2}, 0, '... still no cup';
# closed air still gets its own drain and vent in cups mode (a closed cube with a cavity)
write_stl("$T/box.stl", box_tris(0, 0, 0, 20, 20, 20), box_tris(3, 3, 3, 17, 17, 17, 1));
$r = STLSlicer::_prepare("$T/box.stl", undef, { drains => { cups => 1 } }, {}, undef);
is $r->{drains}{enclosed}, 1, 'a closed cavity in cups mode: still drained';
is scalar @{ $r->{cuts} }, 2, '... with a drain and a vent';
is_deeply $r->{drains}{cup_cut}, [0, 0], '... neither counted as a cup vent';

# the plan
my $P = STLSlicer::Profile->new->params('elegoo-saturn-4', 'default', 0.03);
my $J = STLSlicer::Job::inspect(parts => [{ stl => "$T/cup.stl" }], name => 'cup', dir => "$T/slices", params => $P,
                                printer => 'elegoo-saturn-4', resin => 'default', created => '2026-01-01T00:00:00Z')->{job};
my $plan = sub (%c) { STLSlicer::Job::plan(job => $J, params => $P, choices => { parts => [{ orient => 'c0', %c }] }) };
my $p = $plan->();
ok !exists $p->{placed}[0]{proposals}, 'downloaded (the default): no proposals';
ok !$p->{placed}[0]{drains}, '... and no holes';
my $e = eval { $plan->(accept => ['vent']); 1 } ? undef : $@;
like $e->{reason}, qr/only made for design 'own'/, '... accepting one is refused';
is_deeply $e->{options}, ['own'], '... naming the option';
$e = eval { $plan->(design => 'mine'); 1 } ? undef : $@;
like $e->{reason}, qr/design must be downloaded or own/, 'a bad design value is refused';

$p = $plan->(design => 'own');
my $pr = $p->{placed}[0]{proposals};
is scalar @$pr, 1, 'own design: one proposal';
is $pr->[0]{id}, 'vent', '... a vent';
cmp_ok $pr->[0]{max_cup_mm2}{before}, '>', 200, "... for a cup of $pr->[0]{max_cup_mm2}{before} mm2";
is $pr->[0]{max_cup_mm2}{after}, 0, '... which it removes';
ok !$p->{placed}[0]{drains}, '... not applied until accepted';
my $html = do { open my $f, '<:raw', "$J/report.html" or die; local $/; <$f> };
like $html, qr/Proposed change <b>vent<\/b>.*Not applied/, '... the report offers it';
my $h0 = $p->{plan_hash};

$p = $plan->(design => 'own', accept => ['vent']);
is_deeply $p->{placed}[0]{accepted}, ['vent'], 'accepted';
my @holes = @{ $p->{placed}[0]{drains}{holes} // [] };
is scalar @holes, 1, '... one hole cut';
ok $holes[0]{vents_cup}, '... venting the cup';
is $p->{placed}[0]{prepared}{check}{metrics}{max_cup_mm2}, 0, '... no cup in the part as printed';
isnt $p->{plan_hash}, $h0, '... a different plan';
$html = do { open my $f, '<:raw', "$J/report.html" or die; local $/; <$f> };
like $html, qr/Accepted: it is in this plan/, '... the report says so';
$e = eval { $plan->(design => 'own', accept => ['chamfer']); 1 } ? undef : $@;
like $e->{reason}, qr/no proposal 'chamfer'/, 'an unknown proposal is refused';
is_deeply $e->{options}, ['vent'], '... with the ones there are';

# a cube with no cup: nothing to propose
write_stl("$T/cube.stl", box_tris(0, 0, 0, 10, 10, 10));
my $J2 = STLSlicer::Job::inspect(parts => [{ stl => "$T/cube.stl" }], name => 'cube', dir => "$T/slices", params => $P,
                                 printer => 'elegoo-saturn-4', resin => 'default', created => '2026-01-01T00:00:00Z')->{job};
$p = STLSlicer::Job::plan(job => $J2, params => $P, choices => { parts => [{ design => 'own' }] });
is_deeply $p->{placed}[0]{proposals}, [], 'own design without a cup: nothing proposed';

remove_tree($T);
done_testing;
