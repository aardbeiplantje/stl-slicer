use v5.36;
use Test::More;
use lib 'blib/lib', 'blib/arch', 'lib', 't/lib';
use File::Path qw(make_path remove_tree);
use TestSTL qw(box_tris write_stl run_cli);
use STLSlicer;
use STLSlicer::Plate;
use STLSlicer::Orient;

$ENV{STL2GOO_PROFILES} //= 'profiles';
my $T = 't/tmp4'; remove_tree($T); make_path($T);
my %P = (layer_mm => 0.03, exposure_s => 2.6, size_x => 218.88, size_y => 122.88, size_z => 220);
sub cand ($an, $id) { (grep { $_->{id} eq $id } @{ $an->{candidates} })[0] }
sub refusal ($code) { eval { $code->(); 1 } and return 'no refusal'; ref $@ eq 'HASH' ? $@->{reason} : "died: $@" }

# meshes (overlapping boxes are fine: the raster takes the union)
write_stl("$T/cube.stl", box_tris(0, 0, 0, 20, 20, 20));
write_stl("$T/cup.stl",                                  # open at the top: bottom slab + 4 walls
    box_tris(0, 0, 0, 30, 30, 2), box_tris(0, 0, 0, 2, 30, 25), box_tris(28, 0, 0, 30, 30, 25),
    box_tris(0, 0, 0, 30, 2, 25), box_tris(0, 28, 0, 30, 30, 25));
write_stl("$T/mushroom.stl", box_tris(13, 13, 0, 17, 17, 20), box_tris(0, 0, 20, 30, 30, 23));   # post with a wide cap on top
write_stl("$T/hollow.stl", box_tris(0, 0, 0, 30, 30, 30), box_tris(3, 3, 3, 27, 27, 27, 1));     # closed hollow box

# --- engine numbers ---
my $m = STLSlicer::_orient("$T/cube.stl", [undef], {})->[0];
cmp_ok abs($m->{base_area_mm2} - 400), '<', 25, "cube base ~400 mm2 ($m->{base_area_mm2})";
is $m->{islands}, 0, 'cube: no islands';
cmp_ok $m->{trapped_mm3}, '==', 0, 'cube: nothing trapped';
cmp_ok $m->{max_cup_mm2}, '==', 0, 'cube: no suction cup';
cmp_ok abs($m->{height_mm} - 20), '<', 1e-9, 'cube height';

$m = STLSlicer::_orient("$T/cup.stl", [undef], {})->[0];
cmp_ok abs($m->{max_cup_mm2} - 676), '<', 60, "upright cup: suction cup ~ the 26x26 inside ($m->{max_cup_mm2})";
cmp_ok $m->{trapped_mm3}, '==', 0, 'upright cup: open to the vat, nothing trapped';
my $flip = STLSlicer::Plate::rotation_matrix([180, 0, 0]);
$m = STLSlicer::_orient("$T/cup.stl", [$flip], {})->[0];
cmp_ok $m->{trapped_mm3} / 1000, '>', 10, sprintf('cup upside down: the plate seals it, %.1f ml trapped', $m->{trapped_mm3} / 1000);

$m = STLSlicer::_orient("$T/mushroom.stl", [undef], {})->[0];
cmp_ok $m->{unsupported_mm2}, '>', 100, "mushroom cap over a thin post: unsupported overhang ($m->{unsupported_mm2} mm2)";
cmp_ok $m->{max_cantilever_mm}, '>', 10, "... reaching ~13 mm ($m->{max_cantilever_mm})";
$m = STLSlicer::_orient("$T/mushroom.stl", [$flip], {})->[0];
cmp_ok $m->{unsupported_mm2}, '==', 0, 'mushroom upside down (cap on the plate): no overhang';

$m = STLSlicer::_orient("$T/hollow.stl", [undef], {})->[0];
cmp_ok abs($m->{trapped_mm3} / 1000 - 13.8), '<', 1.5, sprintf('closed hollow box traps its ~13.8 ml inside (%.1f)', $m->{trapped_mm3} / 1000);

is_deeply STLSlicer::_orient("$T/cup.stl", [undef, $flip], {}), STLSlicer::_orient("$T/cup.stl", [undef, $flip], {}), 'engine results are deterministic';

# --- candidates, scores, pick ---
is_deeply STLSlicer::Orient::angles_for_down([0, 0, -1]), [0, 0, 0], 'already down: no rotation';
is_deeply STLSlicer::Orient::angles_for_down([0, 0, 1]), [180, 0, 0], 'top down: 180 about x';
is_deeply STLSlicer::Orient::angles_for_down([1, 0, 0]), [0, 90, 0], '+x down: 90 about y';
for my $d ([0.3, -0.5, 0.81], [-0.7, 0.1, -0.2], [0, 1, 0]) {
    my $r = STLSlicer::Plate::rotation_matrix(STLSlicer::Orient::angles_for_down($d));
    my $l = sqrt($d->[0] ** 2 + $d->[1] ** 2 + $d->[2] ** 2);
    my $z = ($r->[6] * $d->[0] + $r->[7] * $d->[1] + $r->[8] * $d->[2]) / $l;
    cmp_ok abs($z + 1), '<', 1e-3, "angles_for_down turns [@$d] down";
}

my $an = STLSlicer::Orient::analyse("$T/cup.stl", \%P);
is $an->{best_printable_now}, 'c0', 'cup: best printable orientation is upright (as given)';
ok cand($an, 'c1')->{flags}{needs_drains}, 'cup upside down needs drain holes';
ok !cand($an, 'c1')->{printable_now}, '... so it is not printable now';
ok cand($an, 'c0')->{flags}{suction}, 'upright cup is flagged for suction';
like join(' ', @{ cand($an, 'c0')->{risks} }), qr/suction cup of up to \d+ mm2/, 'suction risk is explained';
is_deeply STLSlicer::Orient::analyse("$T/cup.stl", \%P), $an, 'analysis is deterministic';

$an = STLSlicer::Orient::analyse("$T/mushroom.stl", \%P);
ok cand($an, 'c0')->{flags}{needs_supports}, 'mushroom as given needs supports';
my $best = STLSlicer::Orient::pick($an, 'auto');
is_deeply $best->{rotate}, [180, 0, 0], 'auto turns the mushroom cap-down';
like refusal(sub { STLSlicer::Orient::pick($an, 'auto', cosmetic => ['+z']) }), qr/cosmetic sides up .* supports/, 'cap marked cosmetic: auto refuses (supports needed)';
like refusal(sub { STLSlicer::Orient::pick($an, 'c99') }), qr/not a candidate/, 'unknown candidate is refused';
like refusal(sub { STLSlicer::Orient::pick($an, 'auto', cosmetic => ['top']) }), qr/not a side name/, 'bad cosmetic side is refused';
is STLSlicer::Orient::pick($an, 'c0')->{id}, 'c0', 'a candidate can be picked explicitly even if it needs supports';

$an = STLSlicer::Orient::analyse("$T/hollow.stl", \%P);
ok !(grep { $_->{printable_now} } @{ $an->{candidates} }), 'closed hollow box: no candidate is printable without drains';
like refusal(sub { STLSlicer::Orient::pick($an, 'auto') }), qr/drain holes/, 'auto refuses and names drain holes';

# --- CLI ---
my @C = ('--created', '2026-12-22T00:00:00Z');
my ($rc, $j) = run_cli('orient', '--stl', "$T/mushroom.stl", '--top', '3', '--renders', $T);
is $rc, 0, 'orient command' or diag explain $j;
is scalar @{ $j->{candidates} }, 3, '--top 3';
ok $j->{candidates_total} >= 10, "several candidates ($j->{candidates_total})";
my $png = do { open my $f, '<:raw', $j->{candidates}[0]{render} or die "$!"; local $/; <$f> };
is substr($png, 0, 8), "\x89PNG\r\n\x1a\n", 'render is a PNG';

($rc, $j) = run_cli('slice', '--stl', "$T/mushroom.stl", '--out', "$T/m.goo", @C);
is $rc, 0, 'slice as placed';
ok !$j->{parts}[0]{orientation}{printable_now}, 'as placed: not printable without supports';
like join(' ', @{ $j->{warnings} }), qr/part 0: .*needs supports/, 'warning names the part and the need';
($rc, $j) = run_cli('slice', '--stl', "$T/mushroom.stl", '--orient', 'auto', '--out', "$T/m2.goo", @C);
is $rc, 0, 'slice --orient auto';
is_deeply $j->{parts}[0]{rotate}, [180, 0, 0], '... flips the mushroom';
ok $j->{parts}[0]{orientation}{printable_now}, '... and it is printable';
($rc, $j) = run_cli('slice', '--stl', "$T/hollow.stl", '--orient', 'auto', '--out', "$T/h.goo", @C);
is $rc, 2, 'hollow box with --orient auto is refused';
($rc, $j) = run_cli('slice', '--stl', "$T/cube.stl", '--cosmetic', '+z', '--out', "$T/c.goo", @C);
is $rc, 2, '--cosmetic without --orient is refused';
open my $fh, '>', "$T/s.json" or die; print $fh '{"parts":[{"stl":"mushroom.stl","orient":"auto","rotate":[0,0,90]}]}'; close $fh;
($rc, $j) = run_cli('slice', '--scene', "$T/s.json", '--out', "$T/s.goo", @C);
is $rc, 2, "scene part with both 'orient' and 'rotate' is refused";
like $j->{error}{reason}, qr/'rotate' or 'orient'/, '... with the reason';

# --- more candidates (sphere, refined), threads, staircase, hole direction ---
{
    my $c = STLSlicer::Orient::candidates("$T/cube.stl");
    my @sph = grep { $_->{source} eq 'sphere' } @$c;
    ok(@sph >= 20, scalar(@sph) . ' sphere candidates');
    my $worst = 1;
    for my $k (0 .. 199) {                  # any direction is near some candidate
        my $z = 1 - (2 * $k + 1) / 200; my $r = sqrt(1 - $z * $z); my @d = ($r * cos(2.4 * $k), $r * sin(2.4 * $k), $z);
        my ($best) = sort { $b <=> $a } map { $_->{down}[0] * $d[0] + $_->{down}[1] * $d[1] + $_->{down}[2] * $d[2] } @$c;
        $worst = $best if $best < $worst;
    }
    cmp_ok($worst, '>', cos(25 * atan2(1, 1) / 45), sprintf('every direction within 25 deg of a candidate (%.1f)', atan2(sqrt(1 - $worst ** 2), $worst) * 45 / atan2(1, 1)));
    is_deeply([map { $_->{id} } @$c[0 .. 5]], [map { "c$_" } 0 .. 5], 'the first ids stay as they were');
    my $an = STLSlicer::Orient::analyse("$T/mushroom.stl", { %P, threads => 3 });
    my @ref = grep { $_->{source} eq 'refined' } @{ $an->{candidates} };
    ok(@ref >= 4, scalar(@ref) . ' refined candidates near the best');
    like($ref[0]{label}, qr/\Ac\d+ tilted [-+]8 deg about [xy]\z/, "labelled from the one refined ($ref[0]{label})");
    my $an1 = STLSlicer::Orient::analyse("$T/mushroom.stl", { %P, threads => 1 });
    is_deeply($an1, $an, 'the same analysis with 1 and 3 threads');
}
{
    my ($m0, $m45) = @{ STLSlicer::_orient("$T/cube.stl", [undef, STLSlicer::Plate::rotation_matrix([45, 0, 0])], {}) };
    is($m0->{stair_mm2}, 0, 'a cube as is: no layer steps');
    cmp_ok(abs($m45->{stair_mm2} - 4 * 400 * sqrt(0.5)), '<', 0.01, "tilted 45 deg: 4 faces of 400 mm2 x cos 45 ($m45->{stair_mm2})");
    my $j = STLSlicer::Orient::judge($m45, { %P });
    cmp_ok($j->{score}, '>', STLSlicer::Orient::judge({ %$m45, stair_mm2 => 0 }, { %P })->{score}, '... and it costs score');
}
{
    # a 12 mm block with a 1.5 mm square hole along x
    my @t = map { [map { [$_->[2], $_->[1], 12 - $_->[0]] } @$_] } TestSTL::frame_tris(0, 0, 12, 12, 5.25, 5.25, 6.75, 6.75, 0, 12);
    write_stl("$T/xhole.stl", @t);
    my $h = STLSlicer::Orient::holes("$T/xhole.stl");
    is(scalar @$h, 1, 'one small hole found') or diag explain $h;
    is_deeply($h->[0]{axis}, [1, 0, 0], '... along x');
    my $an = STLSlicer::Orient::analyse("$T/xhole.stl", { %P });
    cmp_ok(cand($an, 'c0')->{metrics}{side_hole_mm}, '>', 10, 'as given the hole runs across the layers');
    my $b = $an->{candidates}[0];
    cmp_ok(abs($b->{down}[0]), '>', 0.99, "the best orientation ($b->{id}, $b->{label}) prints it along z");
    is($b->{metrics}{side_hole_mm}, 0, '... with no side hole');
}

{
    # the same kind of hole tilted 30 deg (the whole block turned about y): the hole's own direction is found
    my ($c, $s) = (cos(30 * 3.14159265358979 / 180), sin(30 * 3.14159265358979 / 180));
    my @t = map { [map { [$c * $_->[0] + $s * $_->[2], $_->[1], -$s * $_->[0] + $c * $_->[2]] } @$_] } TestSTL::frame_tris(0, 0, 12, 12, 5.25, 5.25, 6.75, 6.75, 0, 12);
    write_stl("$T/thole.stl", @t);
    my $h = STLSlicer::Orient::holes("$T/thole.stl");
    is(scalar @$h, 1, 'a tilted hole: found once') or diag explain $h;
    cmp_ok(abs($h->[0]{axis}[0] * $s + $h->[0]{axis}[2] * $c), '>', 0.999, "... along its own axis (@{ $h->[0]{axis} })");
    cmp_ok(abs(STLSlicer::Orient::side_hole_mm($h, [0, 0, -1]) - $h->[0]{length_mm} * $s), '<', 0.01, '... printed as given it leans 30 deg: half its length counts');
    cmp_ok(STLSlicer::Orient::side_hole_mm($h, [-$s, 0, -$c]), '<', 0.2, '... turned along it: next to none');
}

remove_tree($T);
done_testing;
