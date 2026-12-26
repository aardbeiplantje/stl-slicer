use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP ();
use lib 'blib/lib', 'blib/arch', 'lib', 't/lib';
use STLSlicer;
use STLSlicer::Profile;
use STLSlicer::Calibrate;
use STLSlicer::Prepare;
use STLSlicer::Orient;
use TestSTL qw(run_cli frame_tris write_stl);

my $tmp = tempdir(CLEANUP => 1);
local $ENV{STL2GOO_PROFILES} = "$tmp/prof";
mkdir "$tmp/slices";
my $J = JSON::PP->new;
sub slurp ($f) { open my $h, '<:raw', $f or die "$f: $!"; local $/; <$h> }

my ($rc, $r) = run_cli('calibrate', '--dir', "$tmp/slices", '--created', '2026-12-23T10:00:00Z');
is($rc, 0, 'calibration plate made') or diag explain $r;
my $jd = $r->{job};
is($r->{features}, 48, '48 features (rows A to F)');
ok(-s "$jd/calib-default-0.03.goo", 'the .goo');
like(slurp("$jd/report.html"), qr/Row A.*<svg.*A8 10/s, 'report with the drawing');
my $c = $J->decode(slurp("$jd/calib.json"));
is($c->{goo_sha256}, $r->{sha256}, 'hash recorded');

# deterministic
($rc, my $r2) = run_cli('calibrate', '--dir', "$tmp/slices", '--name', 'again', '--created', '2026-12-23T10:00:00Z');
is($r2->{sha256}, $r->{sha256}, 'same plate, same bytes');

# the engine sees the arms as cantilevers of 10 mm and more; the only islands it sees are row E's
# (its cell is wider than their 0.4 mm tips)
my $m = STLSlicer::_orient("$jd/calib.stl", [[1,0,0,0,1,0,0,0,1]], {})->[0];
cmp_ok($m->{max_cantilever_mm}, '>', 9.4, "longest overhang measured ($m->{max_cantilever_mm} mm)");
is(scalar(grep { abs($_->{y_mm} - 55) > 7 || abs($_->{z_mm} - 6) > 0.6 } @{ $m->{island_list} }), 0, 'islands only in row E, at its top');
is_deeply($c->{size_mm}, [80, 64, 12], 'the v2 base');
like(slurp("$jd/report.html"), qr/Row D.*Row E.*Row F.*E8 144.*F8 1\.2/s, 'rows D to F in the report and drawing');
is($c->{version}, 3, 'a v3 plate');
# row F: the thin-wall check names the walls under 0.6 mm (0.2 .. 0.5) and not the others
require STLSlicer::Walls;
my @fw = grep { $_->{box}[0] > 54 && $_->{box}[1] > 14 && $_->{box}[4] < 25 } @{ STLSlicer::Walls::find("$jd/calib.stl", undef, 0.6)->{regions} };
is(scalar @fw, 4, 'row F: the 4 walls under 0.6 mm are thin');

# pixels: holes open, pad solid, pins there, arms there
my $p = STLSlicer::Profile->new->params('elegoo-saturn-4', 'default', 0.03);
my ($ax, $ay) = @{ $c->{at} };
my $px = sub ($x, $y, $z) {
    my $L = STLSlicer::goo_layer("$jd/calib-default-0.03.goo", int($z / 0.03));
    my $cx = ($ax - $c->{size_mm}[0] / 2 + $x) / ($p->{size_x} / $L->{w}); my $cy = ($ay - $c->{size_mm}[1] / 2 + $y) / ($p->{size_y} / $L->{h});
    $cx = $L->{w} - $cx if $p->{flip_cols}; $cy = $L->{h} - $cy if $p->{flip_rows};
    return ord substr($L->{pixels}, int($cy) * $L->{w} + int($cx), 1);
};
my %f = map { $_->{id} => $_ } @{ $c->{features} };
is($px->(@{ $f{C8}{at} }, 3.3), 0, 'the 2.5 mm hole is open in the pad');
is($px->(@{ $f{C1}{at} }, 1.0), 0, 'the 0.5 mm hole is open in the base');
is($px->($f{C1}{at}[0] + 3, 29, 3.3), 255, 'the pad is solid between holes');
is($px->(@{ $f{B8}{at} }, 6.0), 255, 'the 1.5 mm pin');
is($px->($f{B8}{at}[0] + 1.5, 22, 6.0), 0, 'air beside it');
is($px->($f{A8}{at}[0], 6 + 9.5, 8.6), 255, 'the 10 mm arm reaches out');
is($px->($f{A8}{at}[0], 6 + 9.5, 7.5), 0, 'nothing under it');
is($px->($f{D1}{at}[0], 43.5, 3.5), 0, 'the 10 deg ramp: air under its far end');
is($px->($f{D1}{at}[0], 43.5, 4.0), 255, '... and its underside just above');
is($px->($f{D8}{at}[0], 43.5, 8.5), 0, 'the 45 deg ramp: air higher up under its far end');
is($px->(@{ $f{E8}{at} }, 6.5), 255, 'the 144 mm2 island');
is($px->($f{E8}{at}[0] + 5, 55, 5.5), 0, '... air under it');
is($px->(@{ $f{E8}{at} }, 5.95), 255, '... on its tip');

# apply: the refusals first
my $bad = sub ($s, $re, $name, $job = $jd) {
    my ($rc, $j) = run_cli('calibrate', '--job', $job, '--survived', $J->encode($s));
    is($rc, 2, "$name: refused");
    like($j->{error}{reason} // '', $re, "$name: reason") or diag explain $j;
    return $j;
};
my $j = $bad->({ cantilever_mm => 7, pin_d_mm => 0.5, hole_d_mm => 0.8, plate => 'ok' }, qr/cantilever_mm 7 is not on the plate/, 'not a feature');
is_deeply($j->{error}{options}, [1, 2, 3, 4, 5, 6, 8, 10, 'none'], 'options are the arms');
$bad->({ cantilever_mm => 4, pin_d_mm => 0.5, hole_d_mm => 0.8, plate => 'meh' }, qr/plate 'meh'/, 'plate result');
$bad->({ cantilever_mm => 4, pin_d_mm => 0.5, plate => 'ok' }, qr/hole_d_mm is missing/, 'missing value');
$bad->({ cantilever_mm => 4, pin_d_mm => 0.5, hole_d_mm => 0.8, plate => 'ok', colour => 1 }, qr/unknown key 'colour'/, 'unknown key');
ok(!-e "$tmp/prof/resins/default.json", 'nothing written yet');

# under-exposed: the exposure goes up, marked not printed
($rc, $j) = run_cli('calibrate', '--job', "$tmp/slices/again", '--survived', '{"plate":"under","notes":"soft pins"}', '--date', '2026-12-23');
is($rc, 0, 'under applied') or diag explain $j;
my $rs = $J->decode(slurp("$tmp/prof/resins/default.json"));
my $L = $rs->{families}{'elegoo-saturn-4'}{layers}{'0.03'};
is($L->{exposure_s}, 3, 'exposure 2.6 -> 3.0 s');
like($L->{calibrated}, qr/not printed yet/, 'marked not printed');
my $pp = STLSlicer::Profile->new->params('elegoo-saturn-4', 'default', 0.03);
like($pp->{exposure_source}, qr/\Aadjusted/, 'plans see it is not printed');

# the old plate has the old exposure now
$bad->({ plate => 'ok', cantilever_mm => 4, pin_d_mm => 0.5, hole_d_mm => 0.8 }, qr/exposure changed since this plate/, 'stale plate');

# a new plate at 3.0 s, printed fine
($rc, $r) = run_cli('calibrate', '--dir', "$tmp/slices", '--name', 'third', '--created', '2026-12-23T11:00:00Z');
$bad->({ cantilever_mm => 4, pin_d_mm => 0.3, hole_d_mm => 0.8, plate => 'ok', island_mm2 => 36 }, qr/slope_deg is missing/, 'v2 needs the ramps', $r->{job});
$j = $bad->({ cantilever_mm => 4, pin_d_mm => 0.3, hole_d_mm => 0.8, plate => 'ok', slope_deg => 30, island_mm2 => 50 }, qr/island_mm2 50 is not on the plate/, 'not an island', $r->{job});
is_deeply($j->{error}{options}, [4, 9, 16, 25, 36, 64, 100, 144, 'none'], 'options are the islands');
($rc, $j) = run_cli('calibrate', '--job', $r->{job}, '--survived', '{"cantilever_mm":4,"pin_d_mm":0.3,"hole_d_mm":0.8,"slope_deg":30,"island_mm2":36,"wall_mm":0.5,"plate":"ok"}', '--date', '2026-12-24');
is($rc, 0, 'ok applied') or diag explain $j;
like(join("\n", @{ $j->{changes} }), qr/cantilever limit: 4 mm \(was the 3 mm default\).*tips stay at 0\.4/s, 'changes listed');
$rs = $J->decode(slurp("$tmp/prof/resins/default.json"));
is($rs->{support_model}{cantilever_max_mm}, 4, 'cantilever stored');
is($rs->{supports}{tip_d_mm}, 0.4, 'tip not below 0.4');
is($rs->{support_model}{hole_min_d_mm}, 0.8, 'smallest hole');
is($rs->{support_model}{wall_min_mm}, 0.5, 'smallest wall');
like(join("\n", @{ $j->{changes} }), qr/smallest wall: 0\.5 mm \(was the 0\.6 mm default\)/, '... listed');
like($rs->{families}{'elegoo-saturn-4'}{layers}{'0.03'}{calibrated}, qr/\Aprinted ok \(calibration plate third, 2026-12-24\)/, 'exposure confirmed');
is(scalar @{ $rs->{calibration} }, 2, 'both prints recorded');
$pp = STLSlicer::Profile->new->params('elegoo-saturn-4', 'default', 0.03);
is($pp->{supports}{cantilever_mm}, 4, 'the support stage gets 4 mm');
is($pp->{wall_min_mm}, 0.5, 'plans get the smallest wall');
is($rs->{support_model}{overhang_min_deg}, 30, 'shallowest overhang stored');
is($pp->{supports}{slope_deg}, 30, '... and the support stage gets it');
is($rs->{supports}{tip_area_per_load}, 0.00698, 'tip area per area held: 2 x 0.126 / 36');
like(join("\n", @{ $j->{changes} }), qr/shallowest overhang without supports: 30 deg \(was the 25 deg default\).*0\.4 mm tip held 36 mm2/s, '... both listed');
is(STLSlicer::Prepare::support_options($pp)->{tip_area_per_load}, 0.00698, '... and the planner uses it');
is(STLSlicer::Orient::_engine($pp)->{slope_deg}, 30, '... the orientation check measures shallow overhangs at 30 deg');
like($pp->{exposure_source}, qr/\Aprinted/, 'printed');
like(slurp("$r->{job}/report.html"), qr/Applied.*cantilever limit: 4 mm/s, 'report shows what was applied');

# adhesion: the bottom exposure goes up
($rc, $r) = run_cli('calibrate', '--dir', "$tmp/slices", '--name', 'fourth', '--created', '2026-12-23T12:00:00Z');
($rc, $j) = run_cli('calibrate', '--job', $r->{job}, '--survived', '{"plate":"adhesion"}');
is($rc, 0, 'adhesion applied');
$rs = $J->decode(slurp("$tmp/prof/resins/default.json"));
is($rs->{families}{'elegoo-saturn-4'}{bottom}{exposure_s}, 50, 'bottom 40 -> 50 s');

# v3 needs the walls; a v2 plate (rows A-E) does not know them
$bad->({ cantilever_mm => 4, pin_d_mm => 0.3, hole_d_mm => 0.8, plate => 'ok', slope_deg => 30, island_mm2 => 36 }, qr/wall_mm is missing/, 'v3 needs the walls', $r->{job});
($rc, $r) = run_cli('calibrate', '--dir', "$tmp/slices", '--name', 'v2', '--created', '2026-12-23T12:30:00Z');
my $c2 = $J->decode(slurp("$r->{job}/calib.json"));
$c2->{version} = 2; $c2->{features} = [grep { $_->{kind} ne 'wall' } @{ $c2->{features} }];
{ open my $h, '>:raw', "$r->{job}/calib.json" or die; print $h $J->encode($c2); close $h }
($rc, $j) = run_cli('calibrate', '--job', $r->{job}, '--survived', '{"cantilever_mm":4,"pin_d_mm":0.3,"hole_d_mm":0.8,"slope_deg":30,"island_mm2":36,"wall_mm":0.5,"plate":"ok"}');
like($j->{error}{reason}, qr/unknown key 'wall_mm'/, 'v2 plate: no walls to report');
($rc, $j) = run_cli('calibrate', '--job', $r->{job}, '--survived', '{"cantilever_mm":4,"pin_d_mm":0.3,"hole_d_mm":0.8,"slope_deg":30,"island_mm2":36,"plate":"ok"}');
is($rc, 0, 'v2 plate applied') or diag explain $j;

# a v1 plate (rows A-C) still applies, without the new rows
($rc, $r) = run_cli('calibrate', '--dir', "$tmp/slices", '--name', 'old', '--created', '2026-12-23T13:00:00Z');
my $cj = $J->decode(slurp("$r->{job}/calib.json"));
$cj->{version} = 1; $cj->{features} = [grep { $_->{kind} !~ /ramp|island/ } @{ $cj->{features} }];
{ open my $h, '>:raw', "$r->{job}/calib.json" or die; print $h $J->encode($cj); close $h }
($rc, $j) = run_cli('calibrate', '--job', $r->{job}, '--survived', '{"cantilever_mm":5,"pin_d_mm":0.5,"hole_d_mm":0.8,"plate":"ok","slope_deg":30}');
is($rc, 2, 'v1 plate: no ramps to report');
like($j->{error}{reason}, qr/unknown key 'slope_deg'/, '... unknown key');
($rc, $j) = run_cli('calibrate', '--job', $r->{job}, '--survived', '{"cantilever_mm":5,"pin_d_mm":0.5,"hole_d_mm":0.8,"plate":"ok"}');
is($rc, 0, 'v1 plate applied') or diag explain $j;

# a measured hole sets the hole compensation; a plate made with it adds what is still missing
($rc, $r) = run_cli('calibrate', '--dir', "$tmp/slices", '--name', 'holes1', '--created', '2026-12-26T10:00:00Z');
my $ok = '"cantilever_mm":4,"pin_d_mm":0.3,"hole_d_mm":0.8,"slope_deg":30,"island_mm2":36,"wall_mm":0.5,"plate":"ok"';
($rc, $j) = run_cli('calibrate', '--job', $r->{job}, '--survived', qq({$ok,"hole_measured":{"d_mm":1.7,"measured_mm":1.5}}));
is($rc, 2, 'hole_measured: a hole that is not on the plate is refused');
is_deeply($j->{error}{options}, [0.5, 0.6, 0.8, 1.0, 1.2, 1.5, 2.0, 2.5, 'none'], '... the options are the holes');
($rc, $j) = run_cli('calibrate', '--job', $r->{job}, '--survived', qq({$ok,"hole_measured":{"d_mm":2.0,"measured_mm":"x"}}));
is($rc, 2, '... and a measurement that is not a number');
($rc, $j) = run_cli('calibrate', '--job', $r->{job}, '--survived', qq({$ok,"hole_measured":{"d_mm":2.0,"measured_mm":1.84}}));
is($rc, 0, 'the 2 mm hole measured 1.84 mm') or diag explain $j;
like(join("\n", @{ $j->{changes} }), qr/hole compensation: 0\.08 mm \(the 2 mm hole measured 1\.84 mm; was none\)/, '... 0.08 mm a side');
$rs = $J->decode(slurp("$tmp/prof/resins/default.json"));
is($rs->{families}{'elegoo-saturn-4'}{holes}{comp_mm}, 0.08, '... stored in the resin family');
$pp = STLSlicer::Profile->new->params('elegoo-saturn-4', 'default', 0.03);
is_deeply([@$pp{qw(hole_comp_mm hole_comp_max_d_mm)}], [0.08, 10], '... and slicing gets it (holes up to 10 mm)');
($rc, $r) = run_cli('calibrate', '--dir', "$tmp/slices", '--name', 'holes2', '--created', '2026-12-26T11:00:00Z');
is($J->decode(slurp("$r->{job}/calib.json"))->{hole_comp_mm}, 0.08, 'the next plate records that its holes were grown');
($rc, $j) = run_cli('calibrate', '--job', $r->{job}, '--survived', qq({$ok,"hole_measured":{"d_mm":2.0,"measured_mm":1.96}}));
like(join("\n", @{ $j->{changes} }), qr/hole compensation: 0\.1 mm \(the 2 mm hole measured 1\.96 mm, with 0\.08 mm already applied; was 0\.08 mm\)/, '... and the rest is added');

# a plan records the compensation, and export uses the plan's even when the profile changed since
write_stl("$tmp/plate.stl", frame_tris(0, 0, 20, 20, 9, 9, 11, 11, 0, 2));
($rc, $j) = run_cli('inspect', '--stl', "$tmp/plate.stl", '--name', 'hc', '--dir', "$tmp/slices", '--created', '2026-12-26T12:00:00Z');
is($rc, 0, 'inspect a plate with a 2 mm hole') or diag explain $j;
($rc, $j) = run_cli('plan', '--job', "$tmp/slices/hc", '--orient', 'c0', '--supports', 'none');
is($rc, 0, 'plan') or diag explain $j;
my $plan = $J->decode(slurp("$tmp/slices/hc/plan.json"));
is_deeply($plan->{hole_comp}, { mm => 0.1, max_d_mm => 10 }, 'the plan records the hole compensation');
like(slurp("$tmp/slices/hc/report.html"), qr/Holes up to 10 mm grow by 0\.10 mm[^<]*Plan \Q$plan->{plan_hash}\E\./, '... and the report says so, before the plan hash');
($rc, $j) = run_cli('export', '--job', "$tmp/slices/hc", '--plan-hash', $plan->{plan_hash});
is($rc, 0, 'export') or diag explain $j;
$rs = $J->decode(slurp("$tmp/prof/resins/default.json"));
$rs->{families}{'elegoo-saturn-4'}{holes}{comp_mm} = 0.25;
{ open my $h, '>:raw', "$tmp/prof/resins/default.json" or die; print $h $J->encode($rs); close $h }
($rc, $j) = run_cli('replay', '--job', "$tmp/slices/hc");
ok($j->{identical}, 'replay after the profile changed: identical (the plan holds the value)') or diag explain $j;

done_testing;
