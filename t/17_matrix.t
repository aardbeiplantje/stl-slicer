use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP ();
use lib 'blib/lib', 'blib/arch', 'lib', 't/lib';
use STLSlicer;
use STLSlicer::Profile;
use STLSlicer::Calibrate;
use TestSTL qw(run_cli);

# the exposure matrix (M7): 8 tiles on one plate, their pixels dimmed from 100 % to 58 % of a layer exposure set
# above the resin's, so one print brackets the exposure
my $tmp = tempdir(CLEANUP => 1);
local $ENV{STL2GOO_PROFILES} = "$tmp/prof";
mkdir "$tmp/slices";
my $J = JSON::PP->new->canonical;
sub slurp ($f) { open my $h, '<:raw', $f or die "$f: $!"; local $/; <$h> }
my $resin_s = STLSlicer::Profile->new->params('elegoo-saturn-4', 'default', 0.03)->{exposure_s};

my ($rc, $r) = run_cli('calibrate', '--matrix', '--dir', "$tmp/slices", '--created', '2026-12-24T10:00:00Z');
is($rc, 0, 'matrix made') or diag explain $r;
is($r->{tiles}, 8, '8 tiles');
my $jd = $r->{job};
my $c = $J->decode(slurp("$jd/calib.json"));
is($c->{kind}, 'matrix', 'calib.json says matrix');
is($c->{resin_exposure_s}, $resin_s, "the resin's exposure ($resin_s s)");
cmp_ok(abs($c->{exposure_s} - $resin_s / 0.79), '<', 0.01, "the layers get $c->{exposure_s} s");
is_deeply([map { $_->{brightness} } @{ $c->{tiles} }], [1, 0.94, 0.88, 0.82, 0.76, 0.7, 0.64, 0.58], 'tile brightness 100 .. 58 %');
ok($c->{tiles}[4]{exposure_s} < $resin_s && $resin_s < $c->{tiles}[3]{exposure_s}, "the resin's exposure lies between T5 and T4 ($c->{tiles}[4]{exposure_s}, $c->{tiles}[3]{exposure_s} s)");
like(slurp("$jd/report.html"), qr/not exactly exposure.*<svg.*T1.*58% = 1\.91 s/s, 'report with the drawing and the caveat');
($rc, my $r2) = run_cli('calibrate', '--matrix', '--dir', "$tmp/slices", '--name', 'again', '--created', '2026-12-24T10:00:00Z');
is($r2->{sha256}, $r->{sha256}, 'same matrix, same bytes');

# pixels: each tile's pad at its brightness, the base at full light, the holes open
my $p = STLSlicer::Profile->new->params('elegoo-saturn-4', 'default', 0.03);
my ($ax, $ay) = @{ $c->{at} };
my $px = sub ($x, $y, $z) {
    my $L = STLSlicer::goo_layer("$jd/matrix-default-0.03.goo", int($z / 0.03));
    my $cx = ($ax - $c->{size_mm}[0] / 2 + $x) / ($p->{size_x} / $L->{w}); my $cy = ($ay - $c->{size_mm}[1] / 2 + $y) / ($p->{size_y} / $L->{h});
    $cx = $L->{w} - $cx if $p->{flip_cols}; $cy = $L->{h} - $cy if $p->{flip_rows};
    return ord substr($L->{pixels}, int($cy) * $L->{w} + int($cx), 1);
};
for my $t (@{ $c->{tiles} }) {
    my ($x0, $y0) = @{ $t->{box} };
    is($px->($x0 + 6.5, $y0 + 15.5, 3), int($t->{brightness} * 255 + 0.5), "$t->{id}: the pad at " . int(100 * $t->{brightness}) . ' %');
    is($px->($x0 + 6.5, $y0 + 15.5, 1), 255, "$t->{id}: the base under it at full light");
}
my ($x0, $y0) = @{ $c->{tiles}[0]{box} };
is($px->($x0 + 4, $y0 + 15.5, 3), 0, 'T1: its 0.6 mm hole is open');
cmp_ok($px->($x0 + 14, $y0 + 22, 6), '>=', 250, 'T1: its 0.8 mm pin');
($x0, $y0) = @{ $c->{tiles}[7]{box} };
is($px->($x0 + 14, $y0 + 22, 6), int(0.58 * 255 + 0.5), 'T8: its 0.8 mm pin at 58 %');
is($px->($x0 + 16, $y0 + 22, 6), 0, '... air beside it');

# apply: the refusals
my $bad = sub ($s, $re, $name) {
    my ($rc, $j) = run_cli('calibrate', '--job', $jd, '--survived', $J->encode($s));
    is($rc, 2, "$name: refused");
    like($j->{error}{reason} // '', $re, "$name: reason") or diag explain $j;
    return $j;
};
my $j = $bad->({ plate => 'ok' }, qr/tile is missing/, 'ok without a tile');
is_deeply($j->{error}{options}, [map { "T$_" } 1 .. 8], '... options are the tiles');
$bad->({ plate => 'ok', tile => 'T9' }, qr/tile 'T9' is not on the plate/, 'no such tile');
$bad->({ plate => 'under', tile => 'T2' }, qr/only given with plate ok/, 'a tile with under');
$bad->({ plate => 'ok', tile => 'T5', cantilever_mm => 4 }, qr/unknown key 'cantilever_mm'/, 'a calibration-plate key');
$j = $bad->({ plate => 'fine' }, qr/plate 'fine'/, 'a bad result');
is_deeply($j->{error}{options}, [qw(ok all_same under over adhesion)], '... the results');

# all_same: nothing changes but the record
($rc, $j) = run_cli('calibrate', '--job', $jd, '--survived', '{"plate":"all_same","notes":"no difference between tiles"}', '--date', '2026-12-24');
is($rc, 0, 'all_same applied') or diag explain $j;
my $rs = $J->decode(slurp("$tmp/prof/resins/default.json"));
is($rs->{families}{'elegoo-saturn-4'}{layers}{'0.03'}{exposure_s}, $resin_s, '... exposure unchanged');
ok(!$rs->{support_model}{pixel_dimming}, '... the printer ignores pixel brightness: recorded');
like($j->{next}, qr/calibrate --printer/, '... use the calibration plate next');

# ok with T4: the exposure becomes T4's, marked not printed
($rc, $r) = run_cli('calibrate', '--matrix', '--dir', "$tmp/slices", '--name', 'm2', '--created', '2026-12-24T11:00:00Z');
$c = $J->decode(slurp("$r->{job}/calib.json"));
($rc, $j) = run_cli('calibrate', '--job', $r->{job}, '--survived', '{"tile":"T4","plate":"ok"}', '--date', '2026-12-24');
is($rc, 0, 'T4 applied') or diag explain $j;
$rs = $J->decode(slurp("$tmp/prof/resins/default.json"));
my $L = $rs->{families}{'elegoo-saturn-4'}{layers}{'0.03'};
is($L->{exposure_s}, 0 + sprintf('%.1f', $c->{tiles}[3]{exposure_s}), "exposure $resin_s -> $L->{exposure_s} s");
like($L->{calibrated}, qr/\Afrom exposure matrix m2 tile T4 \(82 % brightness, an estimate, 2026-12-24\), not printed yet/, '... marked an estimate');
like(join("\n", @{ $j->{warnings} }), qr/print the calibration plate/, '... confirm with the plate');
is($rs->{calibration}[-1]{tile}, 'T4', '... recorded');
like(slurp("$r->{job}/report.html"), qr/Applied.*T4/s, '... in the report');
# the matrix was made for the old exposure: refused now
($rc, $j) = run_cli('calibrate', '--job', $r->{job}, '--survived', '{"tile":"T5","plate":"ok"}');
is($rc, 2, 'the same matrix again after the exposure changed: refused');
like($j->{error}{reason}, qr/exposure changed since this plate was made/, '... reason');

# under: even T1 was too little, the exposure goes past it
($rc, $r) = run_cli('calibrate', '--matrix', '--dir', "$tmp/slices", '--name', 'm3', '--created', '2026-12-24T12:00:00Z');
$c = $J->decode(slurp("$r->{job}/calib.json"));
($rc, $j) = run_cli('calibrate', '--job', $r->{job}, '--survived', '{"plate":"under"}');
is($rc, 0, 'under applied');
$rs = $J->decode(slurp("$tmp/prof/resins/default.json"));
is($rs->{families}{'elegoo-saturn-4'}{layers}{'0.03'}{exposure_s}, 0 + sprintf('%.1f', $c->{tiles}[0]{exposure_s} * 1.15), '... past T1');
like($j->{next}, qr/calibrate --matrix/, '... a new matrix next');

done_testing;
