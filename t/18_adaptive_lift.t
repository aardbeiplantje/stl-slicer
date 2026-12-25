use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP ();
use lib 'blib/lib', 'blib/arch', 'lib', 't/lib';
use TestSTL qw(box_tris write_stl run_cli);
use STLSlicer;
use STLSlicer::Goo;
use STLSlicer::Profile;
use STLSlicer::Job;

# adaptive lift (M6): small layers lift faster, large ones (cured area plus suction cups) slower and higher
my $T = tempdir(CLEANUP => 1);
my $J = JSON::PP->new->canonical;
mkdir "$T/slices";
sub slurp ($f) { open my $h, '<:raw', $f or die "$f: $!"; local $/; <$h> }

# a 5x5 mm pillar (25 mm2) to z 3, a 50x40 slab (2000 mm2) to z 4, the pillar again to z 6
write_stl("$T/step.stl", box_tris(22.5, 17.5, 0, 27.5, 22.5, 3), box_tris(0, 0, 3, 50, 40, 4), box_tris(22.5, 17.5, 4, 27.5, 22.5, 6));
my $p = STLSlicer::Profile->new->params('elegoo-saturn-4', 'default', 0.03);
ok(!$p->{adaptive_lift}, 'off unless the resin family has it');
my $part = { stl => "$T/step.stl", place => { at_x => 100, at_y => 60 } };
my $st0 = STLSlicer::_slice_parts("$T/off.goo", { %$p, created => '2026-12-24T00:00:00Z' }, [$part]);
my $AD = { small_mm2 => 200, large_mm2 => 1500, fast => 1.5, slow => 0.5, extra_mm => 2, jump_mm2 => 500 };
my $pa = { %$p, created => '2026-12-24T00:00:00Z', adaptive_lift => $AD };
my $st = STLSlicer::_slice_parts("$T/on.goo", $pa, [{ %$part, loads => [[4.5, 5.5, 1000]] }]);
my $g0 = STLSlicer::Goo::read("$T/off.goo", layers => 1);
my $g = STLSlicer::Goo::read("$T/on.goo", layers => 1);
is(scalar @{ $g->{layers} }, scalar @{ $g0->{layers} }, 'same layers');
my $L = sub ($z) { $g->{layers}[int($z / 0.03 + 1e-9)] };
my $N = $p->{normal};
is($g->{layers}[2]{lift_speed}, $p->{bottom}{lift_speed}, 'bottom layers keep the bottom motion');
is($L->(2)->{lift_speed}, $N->{lift_speed} * 1.5, 'the pillar lifts 1.5x faster');
is($L->(2)->{lift_mm}, $N->{lift_mm}, '... no higher');
is($L->(3.5)->{lift_speed}, $N->{lift_speed} * 0.5, 'the slab lifts at half speed');
is($L->(3.5)->{lift_mm}, $N->{lift_mm} + 2, '... 2 mm higher');
is($L->(3.5)->{lift2_mm}, $N->{lift2_mm} + 2, '... the second stage too');
is($L->(3.5)->{retract_mm}, $N->{retract_mm} + 2, '... and the retract follows');
is($L->(3.5)->{retract2_mm}, $N->{retract2_mm}, '... its slow last part as before');
is($L->(4.2)->{lift_speed}, $N->{lift_speed} * 1.5, 'the pillar above the slab is fast again');
my $t = (1025 - 200) / 1300;
cmp_ok(abs($L->(5)->{lift_speed} - $N->{lift_speed} * (1.5 - $t)), '<', 1e-3, 'a suction cup over z 4.5..5.5 slows the lift by its load');
cmp_ok(abs($L->(5)->{lift_mm} - ($N->{lift_mm} + 2 * $t)), '<', 1e-4, '... and raises it in proportion');

# a jump: the first layer of a slab that is larger than large_mm2 anyway, so check with a lower large and a jump
my $st2 = STLSlicer::_slice_parts("$T/jump.goo", { %$pa, adaptive_lift => { %$AD, large_mm2 => 5000, jump_mm2 => 500 } }, [$part]);
my $gj = STLSlicer::Goo::read("$T/jump.goo", layers => 1);
my $first = int(3 / 0.03 + 1e-9);
$first++ while $gj->{layers}[$first]{lift_speed} == $N->{lift_speed} * 1.5;
is($gj->{layers}[$first]{lift_speed}, $N->{lift_speed} * 0.5, 'the layer where the area jumps by 1975 mm2 counts as large');
cmp_ok($gj->{layers}[$first + 1]{lift_speed}, '>', $N->{lift_speed} * 0.5, '... the next slab layer by its area only');

# the speed never goes past the second stage's
my $st3 = STLSlicer::_slice_parts("$T/cap.goo", { %$pa, adaptive_lift => { %$AD, fast => 4 } }, [$part]);
my $gc = STLSlicer::Goo::read("$T/cap.goo", layers => 1);
is($gc->{layers}[int(2 / 0.03)]{lift_speed}, $N->{lift2_speed}, 'fast x4 is held at the second stage speed');

# the header time is the sum of the layers as written
sub mtime ($l) {
    my $u = $l->{lift2_mm} - $l->{lift_mm}; my $d = $l->{retract_mm} - $l->{retract2_mm};
    $u = 0 if $u < 0; $d = 0 if $d < 0;
    return $l->{before_lift_s} + $l->{after_lift_s} + $l->{after_retract_s} + $l->{exposure_s} + $l->{off_s}
        + 60 * ($l->{lift_mm} / $l->{lift_speed} + $u / $l->{lift2_speed} + $d / $l->{retract_speed} + $l->{retract2_mm} / $l->{retract2_speed});
}
my $sum = 0; $sum += mtime($_) for @{ $g->{layers} };
cmp_ok(abs($g->{header}{print_time_s} - $sum), '<=', 1, "header print time $g->{header}{print_time_s} s = the layers' sum ($sum)");
is($g->{header}{print_time_s}, int($st->{print_time_s} + 0.5), '... and the stats say the same');
my $sum0 = 0; $sum0 += mtime($_) for @{ $g0->{layers} };
cmp_ok(abs($g0->{header}{print_time_s} - $sum0), '<=', 1, 'without adaptive lift the estimate holds too');
isnt($g->{header}{print_time_s}, $g0->{header}{print_time_s}, 'and the times differ');
STLSlicer::_slice_parts("$T/on2.goo", $pa, [{ %$part, loads => [[4.5, 5.5, 1000]] }]);
is(slurp("$T/on2.goo"), slurp("$T/on.goo"), 'same input, same bytes');

# the profile: limits
my $bad = eval { STLSlicer::Profile::adaptive_lift({ small_mm2 => 2000, large_mm2 => 1000 }) } ? undef : $@;
like($bad->{reason} // '', qr/large_mm2 .* above small_mm2/, 'large must be above small');
$bad = eval { STLSlicer::Profile::adaptive_lift({ slow => 0.05 }) } ? undef : $@;
like($bad->{reason} // '', qr/slow must be a number between 0.2 and 1/, 'slow has limits');
is_deeply(STLSlicer::Profile::adaptive_lift({}), { small_mm2 => 200, large_mm2 => 2000, fast => 1.5, slow => 0.6, extra_mm => 2, jump_mm2 => 0 }, 'defaults');

# a job: a resin with adaptive_lift; the plan records it, the report says it, export and replay use it
local $ENV{STL2GOO_PROFILES} = "$T/prof";
my $dfl = $J->decode(slurp('profiles/resins/default.json'));
$dfl->{families}{'elegoo-saturn-4'}{adaptive_lift} = { small_mm2 => 100, large_mm2 => 1000 };
STLSlicer::Profile->new->save_resin('lifty', { %$dfl, id => 'lifty' });
write_stl("$T/foot.stl", box_tris(0, 0, 0, 50, 40, 1), box_tris(22.5, 17.5, 1, 27.5, 22.5, 6));
my ($rc, $in) = run_cli('inspect', '--stl', "$T/foot.stl", '--resin', 'lifty', '--dir', "$T/slices", '--name', 'step', '--created', '2026-12-24T00:00:00Z');
is($rc, 0, 'inspect') or diag explain $in;
($rc, my $pl) = run_cli('plan', '--job', $in->{job}, '--choices', $J->encode({ supports => 'none' }));
diag explain $pl unless $rc == 0;
my $plan = $J->decode(slurp("$in->{job}/plan.json"));
is_deeply($plan->{adaptive_lift}, { small_mm2 => 100, large_mm2 => 1000, fast => 1.5, slow => 0.6, extra_mm => 2, jump_mm2 => 0 }, 'the plan records it');
like(slurp("$in->{job}/report.html"), qr/Adaptive lift: layers up to 100 mm2 .* lift up to 1\.5x faster .*, layers from 1000 mm2 1\.7x slower and 2\.0 mm higher.*the time above is without it/, 'the report says it');
SKIP: {
    skip 'plan did not verify', 4 unless $pl->{verify}{clean} || $plan->{verify}{clean};
    ($rc, my $ex) = run_cli('export', '--job', $in->{job}, '--plan-hash', $plan->{plan_hash});
    is($rc, 0, 'export') or diag explain $ex;
    my $ge = STLSlicer::Goo::read($ex->{goo}, layers => 1);
    is($ge->{layers}[int(0.6 / 0.03)]{lift_speed}, $N->{lift_speed} * 0.6, 'the export lifts the foot slower');
    is($ge->{layers}[int(3 / 0.03)]{lift_speed}, $N->{lift_speed} * 1.5, '... and the pillar faster');
    ($rc, my $rp) = run_cli('replay', '--job', $in->{job});
    ok($rp->{identical}, 'replay is identical') or diag explain $rp;
}
is_deeply(STLSlicer::Job::cup_loads({ z_mm => 1, metrics => { max_cup_mm2 => 300, cup_z_mm => [2, 4] } }), [[3, 5, 300]], "a part's cup in plate z");
is_deeply(STLSlicer::Job::cup_loads({ z_mm => 0, metrics => { max_cup_mm2 => 9 }, prepared => { check => { metrics => { max_cup_mm2 => 0 } } } }), [], "a prepared part: its check counts");
done_testing;
