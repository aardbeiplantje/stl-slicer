use v5.36;
use Test::More;
use lib 'blib/lib', 'blib/arch', 'lib', 't/lib';
use File::Path qw(make_path remove_tree);
use Digest::SHA qw(sha256_hex);
use TestSTL qw(box_tris write_stl run_cli);
use STLSlicer;
use STLSlicer::Goo;
use STLSlicer::Plate;

my $T = 't/tmp3'; remove_tree($T); make_path($T);
my $PXA = (218.88 / 11520) * (122.88 / 5120);
my %P = (size_x => 218.88, size_y => 122.88, size_z => 220);

# fake mesh_info: boxes by file name "WxDxH"
sub fake_info ($stl, $rot) {
    my ($w, $d, $h) = $stl =~ m/(\d+)x(\d+)x(\d+)/ or die $stl;
    ($w, $d) = ($d, $w) if $rot && abs($rot->[1]) == 1;    # 90 deg about z
    return { min => [0, 0, 0], max => [$w, $d, $h], volume_mm3 => $w * $d * $h, triangles => 12 };
}
for my $n (qw(20x20x10 50x50x10 10x20x5 30x10x5)) { write_stl("$T/$n.stl", box_tris(0, 0, 0, split /x/, $n)) }
sub lay (@parts) { my %o = ref $parts[-1] eq 'HASH' && !exists $parts[-1]{stl} ? %{ pop @parts } : ();
    STLSlicer::Plate::plan(\%P, \@parts, info => \&fake_info, %o) }
sub refusal ($code) { my $r = eval { $code->(); undef }; return ref $@ eq 'HASH' ? $@->{reason} : "no refusal ($@)" }
sub clear ($a, $b, $gap) {
    my @A = ($a->{at}[0] - $a->{size}[0]/2, $a->{at}[1] - $a->{size}[1]/2, $a->{at}[0] + $a->{size}[0]/2, $a->{at}[1] + $a->{size}[1]/2);
    my @B = ($b->{at}[0] - $b->{size}[0]/2, $b->{at}[1] - $b->{size}[1]/2, $b->{at}[0] + $b->{size}[0]/2, $b->{at}[1] + $b->{size}[1]/2);
    return $A[2] + $gap <= $B[0] + 1e-9 || $B[2] + $gap <= $A[0] + 1e-9 || $A[3] + $gap <= $B[1] + 1e-9 || $B[3] + $gap <= $A[1] + 1e-9;
}

# --- layout (plan) ---
my $i = lay({ stl => "$T/20x20x10.stl" });
is_deeply $i->[0]{at}, [109.44, 61.44], 'one part: plate centre (same as M1)';

$i = lay({ stl => "$T/20x20x10.stl" }, { stl => "$T/20x20x10.stl" });
ok clear($i->[0], $i->[1], 3), 'two parts: at least the 3 mm gap apart';
cmp_ok abs(($i->[0]{at}[0] + $i->[1]{at}[0]) / 2 - 109.44), '<', 1e-9, 'two parts: group centred in x';
is $i->[0]{at}[1], $i->[1]{at}[1], 'two equal parts side by side';

$i = lay({ stl => "$T/20x20x10.stl", copies => 6 });
is scalar(@$i), 6, 'copies expand to instances';
my $ok = 1;
for my $a (0 .. 5) { for my $b ($a + 1 .. 5) { $ok &&= clear($i->[$a], $i->[$b], 3) } }
ok $ok, '6 copies: all pairs clear by the gap';
ok !(grep { $_->{at}[0] - 10 < 0 || $_->{at}[0] + 10 > 218.88 || $_->{at}[1] - 10 < 0 || $_->{at}[1] + 10 > 122.88 } @$i), '6 copies: all on the plate';
is_deeply lay({ stl => "$T/20x20x10.stl", copies => 6 }), $i, 'layout is deterministic';

$i = lay({ stl => "$T/20x20x10.stl" }, { stl => "$T/20x20x10.stl" }, { gap_mm => 10 });
ok clear($i->[0], $i->[1], 10), '--gap 10 is honoured';

$i = lay({ stl => "$T/20x20x10.stl", at => [30, 30] }, { stl => "$T/50x50x10.stl" });
is_deeply $i->[0]{at}, [30, 30], 'fixed part stays where it was put';
ok clear($i->[0], $i->[1], 3), 'auto part avoids the fixed one';
is $i->[1]{placement} // ($i->[1]{fixed} ? 'fixed' : 'auto'), 'auto', 'second part placed automatically';

$i = lay({ stl => "$T/10x20x5.stl", rotate => [0, 0, 90] });
is_deeply [@{ $i->[0]{size} }[0, 1]], [20, 10], 'rotate about z swaps the footprint';

like refusal(sub { lay({ stl => "$T/20x20x10.stl", at => [100, 60] }, { stl => "$T/20x20x10.stl", at => [110, 60] }) }),
    qr/closer than the 3\.0 mm gap/, 'overlapping fixed parts are refused';
like refusal(sub { lay({ stl => "$T/20x20x10.stl", at => [5, 60] }) }), qr/outside the platform/, 'fixed part off the plate is refused';
like refusal(sub { lay({ stl => "$T/20x20x10.stl", at => [50, 50], copies => 2 }) }), qr/copies must be 1/, "'at' with copies is refused";
like refusal(sub { lay({ stl => "$T/50x50x10.stl", copies => 20 }) }), qr/do not fit .* \d+ of 20 placed/, 'too many copies are refused';
like refusal(sub { lay({ stl => "$T/20x20x10.stl", colour => 'red' }) }), qr/unknown key 'colour'/, 'unknown part key is refused';
like refusal(sub { lay({ stl => "$T/nope.stl" }) }), qr/does not exist/, 'missing stl is refused';
# --- exact footprints (real meshes) ---
use TestSTL qw(frame_tris);
my %FP = (info => sub ($s, $r) { STLSlicer::mesh_info($s, $r) }, footprint => sub ($s, $r, $c) { STLSlicer::mesh_footprint($s, $r, $c) });
write_stl("$T/L.stl", box_tris(0, 0, 0, 60, 20, 10), box_tris(0, 20, 0, 20, 60, 10));
my $f = STLSlicer::mesh_footprint("$T/L.stl", undef, 0.5);
is_deeply [@$f{qw(w h)}], [121, 121], 'footprint grid covers the part';
my $fcov = $f->{mask} =~ tr/\1//;
ok $fcov >= 8000 && $fcov <= 8400, "L footprint covers its area, conservatively ($fcov cells of 0.25 mm2 for 2000 mm2)";
is substr($f->{mask}, 100 * 121 + 60, 1), "\0", 'the notch of the L is free';
my $rot = STLSlicer::mesh_footprint("$T/L.stl", STLSlicer::Plate::rotation_matrix([0, 0, 90]), 0.5);
is $rot->{mask} =~ tr/\1//, $fcov, 'rotated about z: same area';

like refusal(sub { STLSlicer::Plate::plan(\%P, [{ stl => "$T/L.stl", copies => 4 }], info => $FP{info}) }), qr/3 of 4 placed/,
    'four 60 mm Ls do not fit by bounding boxes';
$i = STLSlicer::Plate::plan(\%P, [{ stl => "$T/L.stl", copies => 4 }], %FP);
is scalar @$i, 4, '... but do by footprints (one nests in the notch of another)';
my $nested = 0;
for my $a (@$i) { for my $b (@$i) {
    my ($dx, $dy) = map { $b->{at}[$_] - $a->{at}[$_] } 0, 1;
    next unless abs($dx) < 63 && abs($dy) < 63;       # boxes closer than the gap
    next if $a == $b;
    $nested++;
    ok $dx >= 23 - 1e-9 && $dy >= 23 - 1e-9 || $dx <= -23 + 1e-9 && $dy <= -23 + 1e-9, sprintf('nested Ls keep the gap (offset %.1f, %.1f)', $dx, $dy);
} }
ok $nested, 'at least one pair is nested';
is_deeply STLSlicer::Plate::plan(\%P, [{ stl => "$T/L.stl", copies => 4 }], %FP), $i, 'footprint layout is deterministic';

write_stl("$T/ring.stl", frame_tris(0, 0, 50, 50, 10, 10, 40, 40, 0, 5));
write_stl("$T/small.stl", box_tris(0, 0, 0, 15, 15, 5));
$i = STLSlicer::Plate::plan(\%P, [{ stl => "$T/ring.stl" }, { stl => "$T/small.stl" }], %FP);
my ($ring, $small) = @$i;
ok abs($small->{at}[0] - $ring->{at}[0]) + 7.5 <= 15 - 3 + 1e-9 && abs($small->{at}[1] - $ring->{at}[1]) + 7.5 <= 15 - 3 + 1e-9,
    sprintf('a small part goes in the hole of a ring, clear by the gap (%.1f, %.1f from its centre)', map { $small->{at}[$_] - $ring->{at}[$_] } 0, 1);
$i = STLSlicer::Plate::plan(\%P, [{ stl => "$T/ring.stl" }, { stl => "$T/small.stl" }], %FP, gap_mm => 8);
ok abs($i->[1]{at}[0] - $i->[0]{at}[0]) >= 25 + 7.5 + 8 - 1e-9 || abs($i->[1]{at}[1] - $i->[0]{at}[1]) >= 25 + 7.5 + 8 - 1e-9,
    'with an 8 mm gap it no longer fits in the 30 mm hole';
like refusal(sub { STLSlicer::Plate::plan(\%P, [{ stl => "$T/ring.stl", at => [100, 60] }, { stl => "$T/small.stl", at => [100, 66] }], %FP) }),
    qr/closer than the 3.0 mm gap .*footprints are compared/, 'fixed parts too close are refused, by footprint';
$i = STLSlicer::Plate::plan(\%P, [{ stl => "$T/ring.stl", at => [100, 60] }, { stl => "$T/small.stl", at => [100, 60] }], %FP);
is_deeply $i->[1]{at}, [100, 60], 'a fixed part in the hole of a fixed ring is accepted';


is_deeply STLSlicer::Plate::rotation_matrix([0, 0, 90]), [0, -1, 0, 1, 0, 0, 0, 0, 1], '90 deg about z is exact';
is_deeply STLSlicer::Plate::rotation_matrix([90, 0, 0]), [1, 0, 0, 0, 0, -1, 0, 1, 0], '90 deg about x is exact';

# --- CLI, real slicing ---
my @C = ('--created', '2026-12-22T00:00:00Z');
write_stl("$T/cube.stl", box_tris(0, 0, 0, 10, 10, 10));
my ($rc, $j) = run_cli('slice', '--stl', "$T/cube.stl", '--stl', "$T/cube.stl", '--out', "$T/two.goo", @C);
is $rc, 0, 'two parts slice' or diag explain $j;
is scalar @{ $j->{parts} }, 2, 'two parts reported';
ok !exists $j->{model_mm}, 'no single model_mm for a plate';
cmp_ok abs($j->{resin_ml} - 2.0), '<', 0.05, "resin for two 1 ml cubes ($j->{resin_ml})";
my $g = STLSlicer::Goo::read("$T/two.goo", layers => 1, rle => 1);
my (undef, undef, $cov) = STLSlicer::Goo::rle_stats($g->{layers}[100]{rle});
cmp_ok abs($cov * $PXA - 200), '<', 1, 'layer 100 holds both cubes (~200 mm2)';

($rc, $j) = run_cli('slice', '--stl', "$T/cube.stl", '--copies', '3', '--out', "$T/three.goo", @C);
is $rc, 0, '--copies 3 slices';
cmp_ok abs($j->{max_area_mm2} - 300), '<', 1.5, "three cubes ~300 mm2 per layer ($j->{max_area_mm2})";

open my $fh, '>', "$T/scene.json" or die; print $fh <<'EOF'; close $fh;
{ "gap_mm": 5,
  "parts": [ { "stl": "10x20x5.stl", "name": "bar", "rotate": [0, 0, 90], "at": [60, 40] },
             { "stl": "cube.stl", "copies": 2 } ] }
EOF
($rc, $j) = run_cli('slice', '--scene', "$T/scene.json", '--out', "$T/scene.goo", @C);
is $rc, 0, 'scene slices' or diag explain $j;
is $j->{parts}[0]{name}, 'bar', 'scene part name kept';
is_deeply $j->{parts}[0]{at}, [60, 40], 'scene at kept';
is_deeply [@{ $j->{parts}[0]{size_mm} }[0, 1]], [20, 10], 'scene rotate applied';
cmp_ok abs($j->{parts}[0]{placed_mm}{min}[0] - 50), '<', 1e-6, 'placed bounds follow at and rotation';
is $j->{gap_mm}, 5, 'scene gap used';
my $h1 = do { open my $f, '<:raw', "$T/scene.goo" or die; local $/; sha256_hex(<$f>) };
run_cli('slice', '--scene', "$T/scene.json", '--out', "$T/scene2.goo", @C);
my $h2 = do { open my $f, '<:raw', "$T/scene2.goo" or die; local $/; sha256_hex(<$f>) };
is $h1, $h2, 'scene output is byte-identical on re-run';

($rc, $j) = run_cli('slice', '--stl', "$T/cube.stl", '--stl', "$T/cube.stl", '--at', '50,50', '--out', "$T/x.goo");
is $rc, 2, '--at with two parts is refused';
like $j->{error}{reason}, qr/scene file/, '... and points to the scene file';
($rc, $j) = run_cli('slice', '--stl', "$T/cube.stl", '--scene', "$T/scene.json", '--out', "$T/x.goo");
is $rc, 2, '--stl with --scene is refused';
open $fh, '>', "$T/bad.json" or die; print $fh '{"parts":[{"stl":"cube.stl"}], "layout":"tight"}'; close $fh;
($rc, $j) = run_cli('slice', '--scene', "$T/bad.json", '--out', "$T/x.goo");
is $rc, 2, 'unknown scene key is refused';
is_deeply $j->{error}{options}, ['gap_mm', 'parts'], '... with the valid keys as options';

remove_tree($T);
done_testing;
