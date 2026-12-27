# stl-strength CLI (PLAN M12): the beam against beam theory, the policy (missing values, criterion,
# safety by hand, layer direction), refusals with options, determinism, and the PNG sheets.
use v5.36;
use strict;
use warnings;
use Test::More;
use File::Temp ();
use FindBin ();
use Compress::Zlib ();
use lib "$FindBin::Bin/lib";
use TestSTL qw(box_tris write_stl run_bin run_cli);
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/../blib/arch";
use STLSlicer::Strength ();

chdir "$FindBin::Bin/.." or die "cannot chdir to the repository";
my $tmp = File::Temp::tempdir(CLEANUP => 1);
my $beam = "$tmp/beam.stl";
write_stl($beam, box_tris(0, 0, 0, 60, 14, 14));
my $FL3 = 1 * 60 ** 3 / (3 * 2000 * (14 * 14 ** 3 / 12));    # F L^3 / 3EI for 1 N, mm
my @beam = ('--stl', $beam, '--fix', '-x', '--load', '+x=0,0,-1', '--nu', '0.3', '--modulus-mpa', '2000', '--cell', '2', '--no-compare');
my $bin = 'bin/stl-strength';

# the JSON without seconds and without the output paths (those name each run's own folder; the PNG bytes are compared)
sub strip_seconds ($j) { my %c = %$j; delete @c{qw(seconds files pictures)}; return JSON::PP->new->canonical->encode(\%c) }

# 1. the tip: displacement_mm is the largest node displacement, not the mean of the end face. It reads
# about 1.5 % above the mean tip (measured ratio 1.026); the test allows 0.03 around the beam theory 1.011.
{
    my ($c, $j) = run_bin($bin, @beam, '--strength-mpa', '50', '--elongation-pct', '5');
    is($c, 0, 'beam runs');
    my $ratio = $j->{displacement_mm} / $FL3;
    ok(abs($ratio - 1.011) < 0.03, sprintf('beam: max node displacement %.4f of FL^3/3EI (1.011 +/- 0.03; the max node is above the mean tip)', $ratio))
        or diag("ratio $ratio");
}

# 2. no strength: no safety factor, and a line in missing
{
    my ($c, $j) = run_bin($bin, @beam);
    is($c, 0, 'beam without a strength runs');
    ok(!defined $j->{safety}{in_plane} && !defined $j->{safety}{governing} && !defined $j->{safety}{ok}, 'no strength: safety is null');
    ok((grep { m/tensile strength/ } @{ $j->{missing} }), 'no strength: a line in missing');
    ok(defined $j->{displacement_mm}, 'with the modulus given, displacement is reported');
    my ($c2, $j2) = run_bin($bin, '--stl', $beam, '--fix', '-x', '--load', '+x=0,0,-1', '--cell', '2', '--no-compare');
    ok(!defined $j2->{displacement_mm}, 'no modulus: displacement is null');
    ok((grep { m/modulus/ } @{ $j2->{missing} }), 'no modulus: a line in missing');
}

# 3. safety by hand: strength / peak (the criterion is the largest principal at elongation 5). The
# load is 1000 N and the strength 50000 MPa, so the rounded peak (4 places) and factor (3 places) are
# within 1e-5 of the unrounded ones.
{
    my ($c, $j) = run_bin($bin, '--stl', $beam, '--fix', '-x', '--load', '+x=0,0,-1000', '--nu', '0.3', '--modulus-mpa', '2000',
                          '--cell', '2', '--no-compare', '--strength-mpa', '50000', '--elongation-pct', '5');
    my $by_hand = 50000 / $j->{stress}{peak_mpa};
    ok(abs($j->{safety}{in_plane} - $by_hand) <= 1e-5 * $by_hand, sprintf('safety in_plane = 50000 / peak = %.3f', $by_hand));
    is($j->{stress}{criterion}, 'largest principal', 'elongation 5: largest principal stress');
    ok($j->{safety}{ok} ? 1 : 0, 'the beam passes a 2.5 safety (in-plane peak is far below 50 MPa)');
}

# 4. elongation above 20 %: von Mises
{
    my ($c, $j) = run_bin($bin, @beam, '--strength-mpa', '50', '--elongation-pct', '30');
    is($j->{stress}{criterion}, 'von Mises', 'elongation 30: von Mises is the criterion');
    is($j->{stress}{peak_mpa}, $j->{stress}{vm_peak_mpa}, 'elongation 30: the peak is the von Mises maximum');
}

# 5. layer direction x: across the layers at the root there is tension
{
    my ($c, $j) = run_bin($bin, @beam, '--strength-mpa', '50', '--elongation-pct', '5', '--layer-dir', '1,0,0');
    ok($j->{across_layers}{peak_mpa} > 0, sprintf('layer-dir x: across-layer tension %.4f MPa', $j->{across_layers}{peak_mpa}));
    ok($j->{across_layers}{at_mm}[0] < 6, 'layer-dir x: the across-layer peak is near the root (x < 6 mm)');
}

# 6. a load on a piece no fixed face holds: refused, exit 2
{
    my $two = "$tmp/two.stl";
    write_stl($two, box_tris(0, 0, 0, 10, 10, 10), box_tris(20, 0, 0, 30, 10, 10));
    my ($c, $j) = run_bin($bin, '--stl', $two, '--fix', '-x', '--load', '+x=0,0,-1', '--cell', '1', '--no-compare');
    is($c, 2, 'loaded piece not held: exit 2');
    like($j->{error}{reason} // '', qr/a loaded piece is not held by any fixed face/, 'loaded piece not held: the engine text');
    ok(scalar @{ $j->{error}{options} // [] }, 'loaded piece not held: options are given');
}

# 7. bad inputs are refused with options
{
    my ($c1, $j1) = run_bin($bin, @beam, '--fix', 'top');
    is($c1, 2, 'bad WHERE: exit 2');
    ok(scalar @{ $j1->{error}{options} // [] } > 0, 'bad WHERE: options name the sides and the box form');
    my @nofix = grep { $_ ne '--fix' && $_ ne '-x' } @beam;
    my ($c2, $j2) = run_bin($bin, @nofix);
    is($c2, 2, 'missing --fix: exit 2');
    like($j2->{error}{reason} // '', qr/--fix/, 'missing --fix: the reason names it');
    my @noload = ('--stl', $beam, '--fix', '-x', '--cell', '2');
    my ($c3, $j3) = run_bin($bin, @noload);
    is($c3, 2, 'missing --load: exit 2');
    like($j3->{error}{reason} // '', qr/--load/, 'missing --load: the reason names it');
    my ($c4, $j4) = run_bin($bin, '--stl', $beam, '--fix', '-x', '--load', '+x=0,0,0', '--cell', '2');
    is($c4, 2, 'zero force: exit 2');
    like($j4->{error}{reason} // '', qr/zero force/, 'zero force: refused');
    ok(scalar @{ $j4->{error}{options} // [] }, 'zero force: options given');
    my ($c5, $j5) = run_bin($bin, @beam, '--dir', "$tmp/no-such-dir");
    is($c5, 2, '--dir must exist: exit 2');
}

# 8. determinism: the same JSON (apart from seconds) and the same PNG bytes, for two runs and for 1 and 4 threads
{
    my @args = (@beam, '--strength-mpa', '50', '--elongation-pct', '5');
    my ($d1, $d2) = ("$tmp/run1", "$tmp/run2");
    mkdir $_ for $d1, $d2;
    my ($c1, $j1) = run_bin($bin, @args, '--dir', $d1, '--threads', '1');
    my ($c2, $j2) = run_bin($bin, @args, '--dir', $d2, '--threads', '4');
    is($c1 + $c2, 0, 'determinism: both runs ok');
    is(strip_seconds($j1), strip_seconds($j2), 'determinism: same JSON for 1 and 4 threads (apart from seconds)');
    my $same_png = 1;
    for my $f (qw(setup.png stress.png section.png)) {
        my ($a, $b) = map { do { local $/; open my $fh, '<:raw', "$_/$f" or die; <$fh> } } $d1, $d2;
        $same_png = 0 unless defined $a && $a eq $b;
    }
    ok($same_png, 'determinism: the three PNGs are byte-identical for 1 and 4 threads');
}

# 9. the PNG sheets: headers, and setup.png has orange (fixed) and purple (loaded) pixels
{
    my $d = "$tmp/png";
    mkdir $d;
    my ($c, $j) = run_bin($bin, @beam, '--strength-mpa', '50', '--elongation-pct', '5', '--dir', $d);
    is($c, 0, 'sheets: run ok');
    is(scalar @{ $j->{files} }, 5, "sheets: report, strength.json and three pictures listed");
    my %have;
    for my $f (qw(setup.png stress.png section.png)) {
        open my $fh, '<:raw', "$d/$f" or die "$f: $!";
        local $/; my $b = <$fh>; close $fh;
        ok(substr($b, 0, 8) eq "\x89PNG\r\n\x1a\n", "$f has a PNG header");
        my ($w, $h) = unpack 'NN', substr($b, 16, 8);
        my $z = ''; my $p = 8;
        while ($p < length $b) {
            my $len = unpack 'N', substr($b, $p, 4);
            $z .= substr($b, $p + 8, $len) if substr($b, $p + 4, 4) eq 'IDAT';
            $p += 12 + $len;
        }
        my $raw = Compress::Zlib::uncompress($z);
        my $stride = 1 + 3 * $w;
        my $pix = '';
        $pix .= substr($raw, $_ * $stride + 1, 3 * $w) for 0 .. $h - 1;
        $have{$f} = { orange => scalar(() = $pix =~ m/\xE6\x78\x00/g), purple => scalar(() = $pix =~ m/\x96\x00\xC8/g) };
    }
    ok($have{'setup.png'}{orange} > 0, 'setup.png has orange (fixed) pixels');
    ok($have{'setup.png'}{purple} > 0, 'setup.png has purple (loaded) pixels');
}

# 10. the force scales the stress linearly: 10 x the force, 10 x the peak
{
    my ($c1, $j1) = run_bin($bin, '--stl', $beam, '--fix', '-x', '--load', '+x=0,0,-1000', '--nu', '0.3', '--modulus-mpa', '2000',
                            '--cell', '2', '--no-compare', '--strength-mpa', '50');
    my ($c2, $j2) = run_bin($bin, '--stl', $beam, '--fix', '-x', '--load', '+x=0,0,-10000', '--nu', '0.3', '--modulus-mpa', '2000',
                            '--cell', '2', '--no-compare', '--strength-mpa', '50');
    ok($c1 == 0 && $c2 == 0 && abs($j2->{stress}{peak_mpa} / $j1->{stress}{peak_mpa} - 10) < 1e-5,
       'force scales stress linearly (10 x force, 10 x peak; the loads are 1000 and 10000 N so the rounding is small)');
}

# 11. the cell: outside 0.05..5 mm is refused; a grid over --mem-max is refused and the cell that fits is named
{
    my ($c1, $j1) = run_bin($bin, @beam, '--cell', '6');
    is($c1, 2, '--cell 6: refused');
    ok(scalar @{ $j1->{error}{options} // [] }, '--cell 6: options give the range');
    my ($c2, $j2) = run_bin($bin, @beam, '--cell', '0.05', '--mem-max', '64');
    is($c2, 2, 'a grid over --mem-max: refused');
    like(join(' ', @{ $j2->{error}{options} // [] }), qr/--cell \d/, 'a grid over --mem-max: the options name the cell that fits');
}

# 12. the safety verdict, branch by branch (governing factor, wanted, change of the peak with a 1.5 x cell)
{
    my $sv = \&STLSlicer::Strength::safety_verdict;
    my @cases = (
        # governing, wanted, change %, ok (undef = null), a note expected
        [4.0,   2.5, 30,    1,     1, 'uncertain: 4.0 / 1.3 = 3.08 still at or above 2.5 -> true, with a note'],
        [2.6,   2.5, 30,    undef, 1, 'uncertain: 2.6 / 1.3 = 2.00 under 2.5 and the plain 2.6 at or above -> null'],
        [2.0,   2.5, 30,    0,     1, 'uncertain: the plain factor 2.0 under 2.5 -> false'],
        [4.0,   2.5, -30,   1,     1, 'a fall of 30 % is uncertain as well (size only)'],
        [2.6,   2.5, 15,    1,     0, 'a change of exactly 15 % is not above the limit: the plain 2.6 is true'],
        [2.4,   2.5, 15,    0,     0, 'a change of exactly 15 %: the plain 2.4 is false'],
        [2.6,   2.5, 10,    1,     0, 'a change of 10 %: the plain factor decides (true)'],
        [2.0,   2.5, undef, 0,     0, 'no coarser run, factor under wanted -> false, no note'],
        [2.6,   2.5, undef, undef, 1, 'no coarser run, factor between wanted and 2 x wanted -> null with a note'],
        [5.0,   2.5, undef, 1,     1, 'no coarser run, factor at 2 x wanted -> true with a note'],
        [undef, 2.5, 30,    undef, 1, 'no strength: null with a note'],
    );
    for my $c (@cases) {
        my ($g, $w, $ch, $want, $note_wanted, $label) = @$c;
        my ($ok, $note) = $sv->($g, $w, $ch);
        my $ok_good = defined $want ? (defined $ok && $ok == $want) : !defined $ok;
        ok($ok_good && ($note_wanted ? defined $note : !defined $note), "safety verdict: $label")
            or diag(sprintf('got ok %s, note %s', $ok // 'null', $note // 'none'));
    }
}

# 13. the y views are drawn z up (STLSlicer::Strength::_upright). The engine's image of a y side has
# width z and height x (x down). One red pixel at x 0, z 3 of a 3 x 4 (x by z) part: seen from +y (+x left)
# it is top right; seen from -y (+x right) it is top left; the y section (seen from -y) is top left.
{
    my $up = \&STLSlicer::Strength::_upright;
    my $red = "\xff\x00\x00";
    my $px = sub ($img, $w, $x, $y) { substr($img, ($y * $w + $x) * 3, 3) };
    my $blank = "\xff" x (4 * 3 * 3);            # engine image: w = nz = 4, h = nx = 3
    my $pos_img = $blank; substr($pos_img, (2 * 4 + 3) * 3, 3) = $red;    # +y: px = z = 3, py = h-1-x = 2
    my $neg_img = $blank; substr($neg_img, (2 * 4 + 0) * 3, 3) = $red;    # -y: z mirrored, px = 0
    my $sec_img = $blank; substr($sec_img, (2 * 4 + 3) * 3, 3) = $red;    # section: not mirrored
    my $pos = $up->({ axis => 1, positive => 1, w => 4, h => 3, rgb => $pos_img }, 0);
    my $neg = $up->({ axis => 1, positive => 0, w => 4, h => 3, rgb => $neg_img }, 0);
    my $sec = $up->({ axis => 1, positive => 0, w => 4, h => 3, rgb => $sec_img }, 1);
    is("$pos->{w}x$pos->{h}", '3x4', 'y views: the image is x by z (3 x 4)');
    ok($px->($pos->{rgb}, 3, 2, 0) eq $red && $px->($pos->{rgb}, 3, 0, 0) ne $red, 'y view from +y: x 0, z 3 is top right (+x left, z up)');
    ok($px->($neg->{rgb}, 3, 0, 0) eq $red && $px->($neg->{rgb}, 3, 2, 0) ne $red, 'y view from -y: x 0, z 3 is top left (+x right, z up)');
    ok($px->($sec->{rgb}, 3, 0, 0) eq $red, 'y section (from -y): x 0, z 3 is top left');
    my $x_view = { axis => 0, positive => 1, w => 4, h => 3, rgb => $blank };
    is($up->($x_view, 0), $x_view, 'x views are the engine\'s own image (z is already up)');
}

# 14. the y views, end to end through the engine: a tower (x 0..4, z 10..30) on a base (x 0..20, z 0..10),
# fixed on the x = 0 face and loaded on the top of the tower. From +y (+x left) the fixed face is the right
# edge; from -y (+x right) it is the left edge; the load is at the top (z up).
{
    my $tower = "$tmp/tower.stl";
    write_stl($tower, box_tris(0, 0, 0, 20, 10, 10), box_tris(0, 0, 10, 4, 10, 30));
    my $res = eval { STLSlicer::Strength::run(stl => $tower, fix => ['-x'], load => ['+z=0,0,-10'], cell => 1, compare => 0) };
    ok(ref $res, 'tower: the run is ok') or diag($@);
    my $views = $STLSlicer::Strength::LAST_VIEWS{setup} // [];
    my ($pos) = grep { $_->{axis} == 1 && $_->{positive} } @$views;
    my ($neg) = grep { $_->{axis} == 1 && !$_->{positive} } @$views;
    my $orange = sub ($p) { $p eq "\xE6\x78\x00" };    # fixed 230,120,0
    my $purple = sub ($p) { $p eq "\x96\x00\xC8" };    # loaded 150,0,200
    my $count = sub ($v, $test, $col = undef, $row = undef) {
        my $n = 0;
        for my $y (0 .. $v->{h} - 1) {
            next if defined $row && $y != $row;
            for my $x (0 .. $v->{w} - 1) {
                next if defined $col && $x != $col;
                $n++ if $test->(substr($v->{rgb}, ($y * $v->{w} + $x) * 3, 3));
            }
        }
        return $n;
    };
    ok($pos && $neg, 'tower: both y views are in the renders');
    if ($pos && $neg) {
        is($pos->{w}, 20, 'tower: a y view is 20 wide (x)');
        is($pos->{h}, 30, 'tower: and 30 high (z)');
        # 29 orange: the top layer at x 0 is also loaded, so the engine marks it both (black)
        is($count->($pos, $orange, 19), 29, 'from +y: the fixed face is the right edge (x 0), 29 layers (the top one is also loaded)');
        is($count->($pos, $orange, 0), 0, 'from +y: nothing fixed on the left edge');
        ok($count->($pos, $purple, undef, 0) > 0, 'from +y: the load is on the top row (z up)');
        is($count->($neg, $orange, 0), 29, 'from -y: the fixed face is the left edge (x 0), 29 layers');
        is($count->($neg, $orange, 19), 0, 'from -y: nothing fixed on the right edge');
        ok($count->($neg, $purple, undef, 0) > 0, 'from -y: the load is on the top row (z up)');
    }
}

# 15. crumbs, end to end: a 1 mm cube (under 0.5 % of the solid) that the load touches is dropped with a
# risk line; a load that touches only that cube is refused (exit 2, with the options)
{
    my $crumb = "$tmp/crumb.stl";
    write_stl($crumb, box_tris(0, 0, 0, 20, 5, 5), box_tris(22, 0, 0, 23, 1, 1));
    my ($c, $j) = run_bin($bin, '--stl', $crumb, '--fix', '-x', '--load', 'box:19.5,-0.5,-0.5,23.5,1.5,1.5=0,0,-1', '--cell', '1', '--no-compare');
    is($c, 0, 'crumb beside a held block: the run is ok');
    is($j->{pieces}{crumbs_loaded}, 1, 'crumb beside a held block: one crumb dropped and counted');
    ok((grep { m/crumbs/ } @{ $j->{risks} }), 'crumb beside a held block: a risk line names the crumbs');
    my ($c2, $j2) = run_bin($bin, '--stl', $crumb, '--fix', '-x', '--load', 'box:21.5,-0.5,-0.5,23.5,1.5,1.5=0,0,-1', '--cell', '1', '--no-compare');
    is($c2, 2, 'a load that touches only the crumb: refused, exit 2');
    like($j2->{error}{reason} // '', qr/touches only pieces that are not held/, 'a load that touches only the crumb: the engine text');
    ok(scalar @{ $j2->{error}{options} // [] }, 'a load that touches only the crumb: options given');
}

# 16. the datasheet path: a sheet's tensile strength, elongation and flexural modulus go into the resin
# (datasheet --text -> profiles --new -> stl-strength --resin), and a new resin does not inherit them.
{
    my $sheet = "$tmp/tds.txt";
    open my $sh, '>', $sheet or die; print $sh <<'TDS'; close $sh;
Testlogic Tough Grey Resin
Good compatibility with most DLP, SLA, and LCD 3D printers in the range of 385-405 nm.
Property                                    Method       Metric
Density (liquid resin)                    ASTM D4052   1.17 g/cm3
Shore D Hardness                          ISO868          80D
Tensile Strength                           ISO 527      28 MPa
Elongation at Break                        ISO 527        25%
Flexural Modulus                           ISO 178      2100 MPa
TDS
    my $prof = "$tmp/prof-ds";
    mkdir $prof;
    local $ENV{STL2GOO_PROFILES} = $prof;
    my ($c1, $j1) = run_cli('datasheet', '--text', $sheet);
    is($c1, 0, 'datasheet: the sheet is read') or diag explain $j1;
    my $ds = $j1->{data}{datasheet} // {};
    is($ds->{tensile_mpa}, 28, 'datasheet: tensile 28 MPa is in data.datasheet');
    is($ds->{elongation_pct}, 25, 'datasheet: elongation 25 % is in data.datasheet');
    is($ds->{flexural_modulus_mpa}, 2100, 'datasheet: flexural modulus 2100 MPa is in data.datasheet');
    my $data = "$tmp/ds-data.json";
    open my $dh, '>', $data or die; print $dh JSON::PP->new->canonical->encode($j1->{data}); close $dh;
    my ($c2, $j2) = run_cli('profiles', '--new', 'ds-test-grey', '--data-file', $data);
    is($c2, 0, 'profiles --new takes the datasheet values') or diag explain $j2;
    my ($c3, $j3) = run_cli('profiles', '--new', 'ds-child', '--from', 'ds-test-grey', '--data', '{"name":"child"}');
    is($c3, 0, 'a new resin from the datasheet resin, with no datasheet of its own') or diag explain $j3;
    my $child = STLSlicer::Profile->new->resin('ds-child');
    ok(!exists $child->{datasheet}{tensile_mpa} && !exists $child->{datasheet}{flexural_modulus_mpa},
       'a new resin does not inherit the base\'s tensile or modulus');
    my $r = eval { STLSlicer::Strength::run(stl => $beam, fix => ['-x'], load => ['+x=0,0,-1'], resin => 'ds-test-grey', cell => 2, compare => 0) };
    ok(ref $r, 'stl-strength --resin: the run is ok') or diag(ref $@ ? $@->{reason} : $@);
    if (ref $r) {
        is($r->{material}{strength_mpa}, 28, 'stl-strength --resin: strength from the datasheet');
        is($r->{material}{E_mpa}, 2100, 'stl-strength --resin: modulus from the datasheet');
        is($r->{material}{elongation_pct}, 25, 'stl-strength --resin: elongation from the datasheet');
        like($r->{material}{sources}{strength_mpa} // '', qr/resin ds-test-grey datasheet\.tensile_mpa/, 'stl-strength --resin: the source of the strength is named');
        ok(defined $r->{safety}{in_plane} && $r->{safety}{in_plane} > 0, 'stl-strength --resin: a safety factor is given');
        is($r->{stress}{criterion}, 'von Mises', 'stl-strength --resin: elongation 25 % gives von Mises');
    }
    # a range: the lower end is used, and the source says so; a range the wrong way round, or out of limits, is refused
    my $range = "$tmp/range.json";
    open my $rh, '>', $range or die; print $rh JSON::PP->new->canonical->encode({ name => 'range', datasheet => { tensile_mpa => [20, 30] } }); close $rh;
    my ($c4, $j4) = run_cli('profiles', '--new', 'ds-range', '--data-file', $range);
    is($c4, 0, 'a tensile range [20, 30] is accepted') or diag explain $j4;
    my $rr = eval { STLSlicer::Strength::run(stl => $beam, fix => ['-x'], load => ['+x=0,0,-1'], resin => 'ds-range', cell => 2, compare => 0) };
    ok(ref $rr && $rr->{material}{strength_mpa} == 20 && $rr->{material}{sources}{strength_mpa} =~ /lower end of the range/,
       'a range: the lower end (20) is used, and the source says so');
    for my $bad ([{ tensile_mpa => [30, 20] }, 'low'], [{ tensile_mpa => 300 }, 'tensile_mpa'], [{ elongation_pct => 1500 }, 'elongation_pct'],
                 [{ flexural_modulus_mpa => 0 }, 'flexural_modulus_mpa'], [{ tensile_mpa => [1, 2, 3] }, 'number or']) {
        my ($ds_bad, $what) = @$bad;
        my $f = "$tmp/bad-ds.json";
        open my $bh, '>', $f or die; print $bh JSON::PP->new->canonical->encode({ name => 'bad', datasheet => $ds_bad }); close $bh;
        my ($cb, $jb) = run_cli('profiles', '--new', 'ds-bad', '--data-file', $f);
        is($cb, 2, "datasheet values out of place are refused ($what)");
        like($jb->{error}{reason} // '', qr/\Q$what\E/, "... and the reason names $what");
    }
}

# 17. the policy: the safety note and the rounding of the JSON; small holes are a limit, not a risk of the run
{
    my @beamc = grep { $_ ne '--no-compare' } @beam;
    my ($c, $j) = run_bin($bin, @beamc, '--strength-mpa', '50', '--elongation-pct', '5');    # the compare (1.5 x cell) is on
    is($c, 0, 'policy: beam with the compare runs');
    ok(defined $j->{compare}{change_pct} && abs($j->{compare}{change_pct}) > 15, 'policy: the peak moves more than 15 % with a 1.5 x cell');
    ok($j->{safety}{ok} ? 1 : 0, 'policy: the uncertainty (divided by 1 + |change|/100) still leaves the factor above 2.5: true');
    like($j->{safety}{note} // '', qr/divided by/, 'policy: the note says the uncertainty was applied');
    ok(!(grep { m/small holes/ } @{ $j->{risks} }), 'policy: small holes are not a risk of this run');
    ok((grep { m/small holes/ } @{ $j->{limits} }), 'policy: small holes are a limit');
    my $p = $j->{stress}{peak_mpa};
    is($p, 0 + sprintf('%.4f', $p), 'policy: stresses are rounded to 4 places');
    my $at = $j->{stress}{at_mm};
    ok((grep { $_ == 0 + sprintf('%.3f', $_) } @$at) == 3, 'policy: positions are rounded to 0.001 mm');
    my ($c2, $j2) = run_bin($bin, @beam, '--strength-mpa', '50', '--elongation-pct', '5', '--no-compare');
    is($c2, 0, 'policy: beam without the compare runs');
    like($j2->{safety}{note} // '', qr/refused or skipped/, 'policy: with no coarser run, the note says so');
    ok($j2->{safety}{ok} ? 1 : 0, 'policy: no coarser run, factor at least twice the wanted: true');
}

# the factor after the cell-size check is the third value (null when there was no reduction)
{
    my (undef, undef, $checked) = STLSlicer::Strength::safety_verdict(8.12, 2.5, 30);
    ok(defined $checked && abs($checked - 8.12 / 1.3) < 1e-9, 'safety_verdict: the factor after a 30 % peak change is the third value');
    my (undef, undef, $none) = STLSlicer::Strength::safety_verdict(8.12, 2.5);
    ok(!defined $none, 'safety_verdict: no third value without a cell-size check');
}


done_testing;
