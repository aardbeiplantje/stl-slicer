use v5.36;
use Test::More;
use lib 'blib/lib', 'blib/arch', 'lib', 't/lib';
use File::Path qw(make_path remove_tree);
use TestSTL qw(box_tris frame_tris write_stl run_cli);
use STLSlicer;
use STLSlicer::Goo;

my $T = 't/tmp'; remove_tree($T); make_path($T);
my $PXA = (218.88 / 11520) * (122.88 / 5120);

sub layer_areas ($goo) {
    my $g = STLSlicer::Goo::read($goo, layers => 1, rle => 1);
    my @a;
    for my $l (@{$g->{layers}}) {
        my ($n, $lit, $cov) = STLSlicer::Goo::rle_stats($l->{rle});
        die "pixel count $n" unless $n == 11520 * 5120;
        push @a, $cov * $PXA;
    }
    return ($g, \@a);
}

# 1. a 10 mm cube
write_stl("$T/cube.stl", box_tris(0, 0, 0, 10, 10, 10));
my ($rc, $j) = run_cli('slice', '--stl', "$T/cube.stl", '--out', "$T/cube.goo", '--created', '2026-12-22T00:00:00Z');
is $rc, 0, 'cube slices' or diag explain $j;
is $j->{layers}, 334, '10 mm at 0.03 mm = 334 layers (ceil)';
my ($g, $a) = layer_areas("$T/cube.goo");
is scalar(grep { $_->{checksum_ok} } @{$g->{layers}}), 334, 'all checksums ok';
ok $g->{trailer_ok}, 'trailer ok';
is $g->{header}{software}, 'stl2goo', 'software string';
is $g->{header}{created}, '2026-12-22T00:00:00Z', 'created timestamp from --created';
is $g->{header}{printer_name}, 'Elegoo Saturn 4', 'printer name';
is $g->{header}{y_mirror}, 1, 'y mirror flag';
cmp_ok abs($a->[$_] - 100), '<', 0.5, "cube layer $_ area ~100 mm2 ($a->[$_])" for 0, 100, 332;
is $a->[333], 0, "last layer (sampled at 10.005 mm) is empty, as in Lychee";
is $g->{layers}[0]{exposure_s}, 40, 'bottom exposure on layer 0';
is $g->{layers}[5]{exposure_s}, 32.52, 'transition layer 1 exposure (linear ramp)';
is $g->{layers}[9]{exposure_s}, 2.6, 'normal exposure after the ramp';
is $g->{layers}[0]{after_retract_s}, 3, 'bottom waits on bottom layers';
is $g->{layers}[5]{after_retract_s}, 1, 'normal waits on transition layers';
cmp_ok abs($g->{layers}[0]{z} - 0.03), '<', 1e-6, 'first layer z = one layer height';
cmp_ok abs($j->{resin_ml} - 1.0), '<', 0.01, 'volume ~1 ml';

# 2. determinism: same input + same timestamp = same bytes
($rc, $j) = run_cli('slice', '--stl', "$T/cube.stl", '--out', "$T/cube2.goo", '--created', '2026-12-22T00:00:00Z');
is $rc, 0, 'second slice ok';
{ local $/; open my $x, '<:raw', "$T/cube.goo"; open my $y, '<:raw', "$T/cube2.goo"; ok <$x> eq <$y>, 'byte-identical output' }

# 3. enclosed cavity (inner shell with inward normals) is a hole in the cross-section
write_stl("$T/cavity.stl", box_tris(0, 0, 0, 10, 10, 10), box_tris(3, 3, 3, 7, 7, 7, 1));
($rc, $j) = run_cli('slice', '--stl', "$T/cavity.stl", '--out', "$T/cavity.goo");
is $rc, 0, 'cavity slices';
(undef, $a) = layer_areas("$T/cavity.goo");
cmp_ok abs($a->[50] - 100), '<', 0.5, 'below the cavity: full 100 mm2';
cmp_ok abs($a->[166] - 84), '<', 0.5, "through the cavity: 100 - 16 = 84 mm2 ($a->[166])";

# 4. overlapping shells (self-intersecting union) fill as the union (non-zero rule)
write_stl("$T/overlap.stl", box_tris(0, 0, 0, 10, 10, 5), box_tris(5, 5, 0, 15, 15, 5));
($rc, $j) = run_cli('slice', '--stl', "$T/overlap.stl", '--out', "$T/overlap.goo");
is $rc, 0, 'overlap slices';
(undef, $a) = layer_areas("$T/overlap.goo");
cmp_ok abs($a->[80] - 175), '<', 0.7, "union area 100 + 100 - 25 = 175 mm2 ($a->[80])";

# 5. refusals: exit 2 with a reason
($rc, $j) = run_cli('slice', '--stl', "$T/missing.stl", '--out', "$T/x.goo");
is $rc, 2, 'missing STL refused';
like $j->{error}{reason}, qr/does not exist/, 'reason given';
($rc, $j) = run_cli('slice', '--stl', "$T/cube.stl", '--out', "$T/x.goo", '--resin', 'nope');
is $rc, 2, 'unknown resin refused';
ok ref $j->{error}{options} eq 'ARRAY', 'options listed';
write_stl("$T/big.stl", box_tris(0, 0, 0, 230, 10, 10));
($rc, $j) = run_cli('slice', '--stl', "$T/big.stl", '--out', "$T/x.goo");
is $rc, 2, 'too large model refused';
like $j->{error}{reason}, qr/platform/, 'mentions the platform';
($rc, $j) = run_cli('slice', '--stl', "$T/cube.stl", '--out', "$T/x.goo", '--at', '1,1');
is $rc, 2, 'placement off the plate refused';
($rc, $j) = run_cli('info', '--stl', "$T/cube.stl");
is $rc, 0, 'info ok';
is_deeply $j->{size_mm}, [10, 10, 10], 'info size';

# elephant-foot compensation: the bottom layers' solid shrinks in x and y
{
    require STLSlicer::Profile;
    my $q = STLSlicer::Profile->new(dir => 'profiles')->params('elegoo-saturn-4', 'default', 0.03);
    $q->{created} = '2026-12-24T00:00:00Z';
    write_stl("$T/blk.stl", box_tris(0, 0, 0, 20, 10, 3));
    my %c = (%$q, bottom_xy_comp_mm => 0.1);
    my $px = ($q->{size_x} / $q->{res_x}) * ($q->{size_y} / $q->{res_y});
    my @goo;
    for my $th (1, 4) { $c{threads} = $th; STLSlicer::slice_goo("$T/blk.stl", "$T/blk$th.goo", \%c); push @goo, do { open my $f, '<:raw', "$T/blk$th.goo" or die; local $/; <$f> } }
    ok $goo[0] eq $goo[1], 'compensated: the same bytes with 1 and 4 threads';
    my $g = STLSlicer::Goo::read("$T/blk1.goo", layers => 1, rle => 1);
    my @a = map { my (undef, undef, $cv) = STLSlicer::Goo::rle_stats($g->{layers}[$_]{rle}); $cv * $px } 0, $q->{bottom_layers} - 1, $q->{bottom_layers}, 50;
    cmp_ok abs($a[0] - 19.8 * 9.8), '<', 1, sprintf('bottom layer 0: %.1f mm2 (19.8 x 9.8 = 194)', $a[0]);
    cmp_ok abs($a[1] - $a[0]), '<', 1e-9, '... every bottom layer';
    cmp_ok abs($a[2] - 200), '<', 0.5, sprintf('the first normal layer is not changed (%.1f mm2)', $a[2]);
    cmp_ok abs($a[3] - 200), '<', 0.5, '... nor later ones';
    $c{threads} = 1; delete $c{bottom_xy_comp_mm};
    STLSlicer::slice_goo("$T/blk.stl", "$T/blk0.goo", \%c);
    my $g0 = STLSlicer::Goo::read("$T/blk0.goo", layers => 1, rle => 1);
    my (undef, undef, $c0) = STLSlicer::Goo::rle_stats($g0->{layers}[0]{rle});
    cmp_ok abs($c0 * $px - 200), '<', 0.5, 'without it the bottom is the full 200 mm2';
}

# hole compensation: enclosed holes up to max_d grow in every layer; bigger air and the outside are left
{
    require STLSlicer::Profile;
    my $q = STLSlicer::Profile->new(dir => 'profiles')->params('elegoo-saturn-4', 'default', 0.03);
    $q->{created} = '2026-12-26T00:00:00Z';
    write_stl("$T/holes.stl", frame_tris(0, 0, 20, 20, 9, 9, 11, 11, 0, 2), frame_tris(30, 0, 50, 20, 34, 4, 46, 16, 0, 2));
    my $px = ($q->{size_x} / $q->{res_x}) * ($q->{size_y} / $q->{res_y});
    my %c = (%$q, threads => 1);
    STLSlicer::slice_goo("$T/holes.stl", "$T/h0.goo", \%c);
    $c{hole_comp_mm} = 0.1; $c{hole_comp_max_d_mm} = 10;
    my @goo;
    for my $th (1, 4) { $c{threads} = $th; STLSlicer::slice_goo("$T/holes.stl", "$T/h$th.goo", \%c); push @goo, do { open my $f, '<:raw', "$T/h$th.goo" or die; local $/; <$f> } }
    ok $goo[0] eq $goo[1], 'hole compensation: the same bytes with 1 and 4 threads';
    my $area = sub ($f, $i) { my $g = STLSlicer::Goo::read($f, layers => 1, rle => 1); my (undef, undef, $cv) = STLSlicer::Goo::rle_stats($g->{layers}[$i]{rle}); $cv * $px };
    for my $i (0, 20) {
        my ($a0, $a1) = ($area->("$T/h0.goo", $i), $area->("$T/h1.goo", $i));
        cmp_ok abs($a0 - $a1 - (2.2 * 2.2 - 4)), '<', 0.12, sprintf('layer %d: the 2 mm hole grows to about 2.2 mm (%.2f mm2 less solid; the 12 mm hole and the outside stay)', $i, $a0 - $a1);
    }
    ok !exists $q->{hole_comp_mm}, 'off unless the resin family has holes.comp_mm';
}

remove_tree($T);
done_testing;
