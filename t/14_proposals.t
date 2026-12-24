use v5.36;
use Test::More;
use lib 'blib/lib', 'blib/arch', 'lib', 't/lib';
use File::Path qw(make_path remove_tree);
use TestSTL qw(box_tris sphere_tris write_stl read_stl_tris);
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

# flat (M11): a flat cut at the bottom so that a round part stands on the plate
# the engine: the clip keeps what is above the plane and caps it
write_stl("$T/ball.stl", sphere_tris(0, 0, 10, 10));
my $r0 = STLSlicer::_prepare("$T/ball.stl", undef, {}, {}, undef);
$r = STLSlicer::_prepare("$T/ball.stl", undef, { flat_mm => 2 }, {}, "$T/ball_flat.stl");
cmp_ok abs($r->{flat}{removed_mm3} - ($r0->{volume_mm3} - $r->{volume_mm3})), '<', 1e-6, 'flat 2 mm: the removed volume is the difference';
cmp_ok abs($r->{flat}{removed_mm3} - 3.14159265 * 4 * 28 / 3) / 117.3, '<', 0.03, "... about a 2 mm cap of a 10 mm ball ($r->{flat}{removed_mm3} mm3)";
cmp_ok abs($r->{size}[2] - 18), '<', 1e-4, '... 2 mm lower';
cmp_ok $r->{check}{base_area_mm2}, '>', 100, "... standing on $r->{check}{base_area_mm2} mm2 (was $r0->{check}{base_area_mm2})";
my @low = grep { my $t = $_; !grep { $_->[2] > 1e-3 } @$t } read_stl_tris("$T/ball_flat.stl");
my $cap = 0; $cap += 0.5 * (($_->[1][0] - $_->[0][0]) * ($_->[2][1] - $_->[0][1]) - ($_->[2][0] - $_->[0][0]) * ($_->[1][1] - $_->[0][1])) for @low;
cmp_ok $cap, '<', -100, "... the cap faces down ($cap mm2 signed)";
# through a closed cavity: the cap has the cavity's hole
write_stl("$T/hbox.stl", box_tris(0, 0, 0, 20, 20, 20), box_tris(5, 5, 5, 15, 15, 15, 1));
$r = STLSlicer::_prepare("$T/hbox.stl", undef, { flat_mm => 8 }, {}, undef);
cmp_ok abs($r->{volume_mm3} - (20 * 20 * 12 - 10 * 10 * 7)), '<', 1e-6, 'a cut through a cavity: the volume left is exact';
cmp_ok abs($r->{check}{base_area_mm2} - 300), '<', 2, '... and the base is the ring around it';

# the proposal: the smallest flat that makes the orientation print as it is
my $Jb = STLSlicer::Job::inspect(parts => [{ stl => "$T/ball.stl" }], name => 'ball', dir => "$T/slices", params => $P,
                                 printer => 'elegoo-saturn-4', resin => 'default', created => '2026-01-01T00:00:00Z')->{job};
my $bplan = sub (%c) { STLSlicer::Job::plan(job => $Jb, params => $P, choices => { parts => [{ %c }] }) };
$p = $bplan->();
ok !exists $p->{placed}[0]{proposals}, 'a ball, downloaded: no flat proposed';
$p = $bplan->(design => 'own');
my $o = $p->{placed}[0]{orient};
my ($fl) = grep { $_->{kind} eq 'flat' } @{ $p->{placed}[0]{proposals} };
ok $fl, "own design: a flat is proposed for $o";
is $fl->{id}, "flat-$o", '... named after the orientation';
ok $fl->{this_orient}, '... this one';
ok $fl->{flat_mm} > 0 && $fl->{flat_mm} <= 2, "... $fl->{flat_mm} mm";
cmp_ok $fl->{base_mm2}{after}, '>', $fl->{base_mm2}{before}, "... base $fl->{base_mm2}{before} -> $fl->{base_mm2}{after} mm2";
cmp_ok $fl->{removed_pct}, '<=', 5, "... removing $fl->{removed_pct}%";
is scalar(grep { $_->{kind} eq 'flat' } @{ $p->{placed}[0]{proposals} }), 1, '... and no other orientation (this one is fixed by it)';
ok $p->{placed}[0]{supports}, '... not applied: the ball still gets supports';
$p = $bplan->(design => 'own', accept => [$fl->{id}]);
ok $p->{placed}[0]{prepared}, 'accepted: the part is prepared';
is $p->{placed}[0]{prepared}{flat}{mm}, $fl->{flat_mm}, '... with the flat';
ok !$p->{placed}[0]{supports}, '... and no supports';
cmp_ok abs($p->{placed}[0]{size_mm}[2] - ($fl->{height_mm}{before} - $fl->{flat_mm})), '<', 0.01, '... the part is lower by the flat';
ok !$p->{placed}[0]{prepared}{check}{flags}{weak_base}, '... the base holds';
# a thin shell: the flat would open its closed air onto the plate, so none is proposed
write_stl("$T/shell.stl", sphere_tris(0, 0, 10, 10, 48, 24), map { [reverse @$_] } sphere_tris(0, 0, 10, 9.7, 48, 24));
my $cand = { rotate => [0, 0, 0], flags => { weak_base => 1 } };
is STLSlicer::Prepare::flat_offer("$T/shell.stl", $cand, $P), undef, 'a 0.3 mm shell: no flat (it would cut into the closed air)';
ok STLSlicer::Prepare::flat_offer("$T/ball.stl", $cand, $P), '... the solid ball gets one';

# re-ranking with the change: the orientation chosen needs supports a flat does not fix, so the other orientations
# a flat makes printable are proposed, and accepting one with orient auto chooses it
write_stl("$T/knob.stl", sphere_tris(0, 0, 0, 10, 48, 24), box_tris(8, -3, -3, 25, 3, 3));
my $Jk = STLSlicer::Job::inspect(parts => [{ stl => "$T/knob.stl" }], name => 'knob', dir => "$T/slices", params => $P,
                                 printer => 'elegoo-saturn-4', resin => 'default', created => '2026-01-01T00:00:00Z')->{job};
my $kplan = sub (%c) { STLSlicer::Job::plan(job => $Jk, params => $P, choices => { parts => [{ design => 'own', %c }] }) };
$p = $kplan->(orient => 'c0');
my @alt = grep { $_->{kind} eq 'flat' } @{ $p->{placed}[0]{proposals} };
ok @alt >= 1 && @alt <= 2, scalar(@alt) . ' flat proposal(s) for other orientations';
ok !grep({ $_->{this_orient} || $_->{orient} eq 'c0' } @alt), '... none for c0 itself';
like $alt[0]{why}, qr/in orientation $alt[0]{orient} /, '... the reason names the orientation';
$html = do { open my $f, '<:raw', "$Jk/report.html" or die; local $/; <$f> };
like $html, qr/with <code>"orient"<\/code> auto or $alt[0]{orient}/, '... the report says how to take it';
$e = eval { $kplan->(orient => 'c0', accept => [$alt[0]{id}]); 1 } ? undef : $@;
like $e->{reason}, qr/is for orientation $alt[0]{orient}, but orient 'c0' was chosen/, 'accepting it with another orient is refused';
is_deeply $e->{options}, [$alt[0]{orient}], '... naming the orientation';
$p = $kplan->(accept => [$alt[0]{id}]);
is $p->{placed}[0]{orient}, $alt[0]{orient}, 'with orient auto: the orientation of the flat';
ok $p->{placed}[0]{prepared}{flat}, '... cut';
ok !$p->{placed}[0]{supports}, '... no supports';

remove_tree($T);
done_testing;
