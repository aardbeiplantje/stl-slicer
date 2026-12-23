use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP ();
use lib 'blib/lib', 'blib/arch', 'lib', 't/lib';
use STLSlicer;
use STLSlicer::Profile;
use STLSlicer::Calibrate;
use TestSTL qw(run_cli);

my $tmp = tempdir(CLEANUP => 1);
local $ENV{STL2GOO_PROFILES} = "$tmp/prof";
mkdir "$tmp/slices";
my $J = JSON::PP->new;
sub slurp ($f) { open my $h, '<:raw', $f or die "$f: $!"; local $/; <$h> }

my ($rc, $r) = run_cli('calibrate', '--dir', "$tmp/slices", '--created', '2026-12-23T10:00:00Z');
is($rc, 0, 'calibration plate made') or diag explain $r;
my $jd = $r->{job};
is($r->{features}, 24, '24 features');
ok(-s "$jd/calib-default-0.03.goo", 'the .goo');
like(slurp("$jd/report.html"), qr/Row A.*<svg.*A8 10/s, 'report with the drawing');
my $c = $J->decode(slurp("$jd/calib.json"));
is($c->{goo_sha256}, $r->{sha256}, 'hash recorded');

# deterministic
($rc, my $r2) = run_cli('calibrate', '--dir', "$tmp/slices", '--name', 'again', '--created', '2026-12-23T10:00:00Z');
is($r2->{sha256}, $r->{sha256}, 'same plate, same bytes');

# the engine sees the arms as cantilevers up to 10 mm, and no islands
my $m = STLSlicer::_orient("$jd/calib.stl", [[1,0,0,0,1,0,0,0,1]], {})->[0];
cmp_ok(abs($m->{max_cantilever_mm} - 10), '<', 0.6, "longest arm measured ($m->{max_cantilever_mm} mm)");
is($m->{islands}, 0, 'no islands');

# pixels: holes open, pad solid, pins there, arms there
my $p = STLSlicer::Profile->new->params('elegoo-saturn-4', 'default', 0.03);
my ($ax, $ay) = @{ $c->{at} };
my $px = sub ($x, $y, $z) {
    my $L = STLSlicer::goo_layer("$jd/calib-default-0.03.goo", int($z / 0.03));
    my $cx = ($ax - 35 + $x) / ($p->{size_x} / $L->{w}); my $cy = ($ay - 17 + $y) / ($p->{size_y} / $L->{h});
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

# apply: the refusals first
my $bad = sub ($s, $re, $name) {
    my ($rc, $j) = run_cli('calibrate', '--job', $jd, '--survived', $J->encode($s));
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
($rc, $j) = run_cli('calibrate', '--job', $r->{job}, '--survived', '{"cantilever_mm":4,"pin_d_mm":0.3,"hole_d_mm":0.8,"plate":"ok"}', '--date', '2026-12-24');
is($rc, 0, 'ok applied') or diag explain $j;
like(join("\n", @{ $j->{changes} }), qr/cantilever limit: 4 mm \(was the 3 mm default\).*tips stay at 0\.4/s, 'changes listed');
$rs = $J->decode(slurp("$tmp/prof/resins/default.json"));
is($rs->{support_model}{cantilever_max_mm}, 4, 'cantilever stored');
is($rs->{supports}{tip_d_mm}, 0.4, 'tip not below 0.4');
is($rs->{support_model}{hole_min_d_mm}, 0.8, 'smallest hole');
like($rs->{families}{'elegoo-saturn-4'}{layers}{'0.03'}{calibrated}, qr/\Aprinted ok \(calibration plate third, 2026-12-24\)/, 'exposure confirmed');
is(scalar @{ $rs->{calibration} }, 2, 'both prints recorded');
$pp = STLSlicer::Profile->new->params('elegoo-saturn-4', 'default', 0.03);
is($pp->{supports}{cantilever_mm}, 4, 'the support stage gets 4 mm');
like($pp->{exposure_source}, qr/\Aprinted/, 'printed');
like(slurp("$r->{job}/report.html"), qr/Applied.*cantilever limit: 4 mm/s, 'report shows what was applied');

# adhesion: the bottom exposure goes up
($rc, $r) = run_cli('calibrate', '--dir', "$tmp/slices", '--name', 'fourth', '--created', '2026-12-23T12:00:00Z');
($rc, $j) = run_cli('calibrate', '--job', $r->{job}, '--survived', '{"plate":"adhesion"}');
is($rc, 0, 'adhesion applied');
$rs = $J->decode(slurp("$tmp/prof/resins/default.json"));
is($rs->{families}{'elegoo-saturn-4'}{bottom}{exposure_s}, 50, 'bottom 40 -> 50 s');

done_testing;
