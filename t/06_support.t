use v5.36;
use Test::More;
use lib 'blib/lib', 'blib/arch', 'lib', 't/lib';
use File::Path qw(make_path remove_tree);
use Digest::SHA;
use STLSlicer;
use STLSlicer::Orient;
use STLSlicer::Prepare;
use STLSlicer::Plate;
use TestSTL qw(box_tris write_stl);

# supports (M4 v0): the planner, the built meshes, the check on the same grid
my $T = 't/tmp6'; remove_tree($T); make_path($T);
my $p = { layer_mm => 0.05, exposure_s => 2.6, normal => {} };
sub sha ($f) { Digest::SHA->new(256)->addfile($f, 'b')->hexdigest }
sub sup ($stl, %o) { STLSlicer::_supports($stl, undef, { %o }, {}, $o{out}) }

# a cube on the plate: nothing to support
write_stl("$T/cube.stl", box_tris(0, 0, 0, 10, 10, 10));
my $r = sup("$T/cube.stl");
is $r->{info}{points}, 0, 'a cube on the plate gets no supports';
is $r->{check}{islands}, 0, '... and has no islands';

# a mushroom (8 mm cap edge reach): cantilever supports under the cap, standing on the plate
write_stl("$T/mush.stl", box_tris(8, 8, 0, 12, 12, 8), box_tris(0, 0, 8, 20, 20, 10));
$r = sup("$T/mush.stl", out => "$T/mush_sup.stl");
ok $r->{info}{points} > 0, "mushroom: $r->{info}{points} supports";
is $r->{info}{cantilever}, $r->{info}{points}, '... all for the cantilever';
is $r->{info}{on_part}, 0, '... all on the plate';
ok !grep({ $_->{z_top} != 8 } @{ $r->{points} }), '... all touching the cap underside (z 8)';
is $r->{check}{unsupported_mm2}, 0, '... nothing unsupported after';
is $r->{check}{islands}, 0, '... no islands after';
is $r->{info}{no_contact}, 0, '... every tip found the cap on the exact mesh';
is $r->{info}{through_part}, 0, '... no shaft through the part';
is $r->{info}{touch_part}, 0, '... no base or shaft within 0.3 mm of the part';
my $rw = sup("$T/mush.stl", clear_mm => 5);
ok $rw->{info}{touch_part} > 0, "... with 5 mm clearance, $rw->{info}{touch_part} support(s) flagged next to the stem";
ok -s "$T/mush_sup.stl" > 84, '... the supported part is written';

# a cap underside off the planning grid (z 8.3): the tips are moved onto it exactly
write_stl("$T/mush3.stl", box_tris(8, 8, 0, 12, 12, 8.3), box_tris(0, 0, 8.3, 20, 20, 10.3));
my $r3 = sup("$T/mush3.stl");
ok $r3->{info}{points} > 0, "off-grid cap: $r3->{info}{points} supports";
ok !grep({ abs($_->{z_top} - 8.3) > 1e-5 } @{ $r3->{points} }), '... every tip exactly on the underside (z 8.3)';
ok $r3->{info}{snapped} > 0 && $r3->{info}{max_snap_mm} <= $r3->{info}{cell_mm} / 2 + 1e-9, "... moved at most half a cell ($r3->{info}{max_snap_mm} mm)";
is $r3->{info}{no_contact}, 0, '... none in air';
my $h1 = sha("$T/mush_sup.stl");
sup("$T/mush.stl", out => "$T/mush_sup2.stl");
is sha("$T/mush_sup2.stl"), $h1, '... byte-identical on a second run';
my $before = STLSlicer::Orient::evaluate("$T/mush.stl", undef, $p);
ok $before->{flags}{needs_supports}, '... which needed supports before';
my $after = STLSlicer::Orient::judge($r->{check}, $p);
ok !$after->{flags}{needs_supports}, '... and does not after';

# a floating block above a base: island supports standing on the part below
write_stl("$T/float.stl", box_tris(0, 0, 0, 20, 20, 2), box_tris(5, 5, 6, 9, 9, 8));
$r = sup("$T/float.stl");
ok $r->{info}{island} >= 1, 'floating block: island supports';
is $r->{info}{on_part}, $r->{info}{points}, '... standing on the base below (marks it)';
is $r->{check}{islands}, 0, '... the island is held';
is $r->{points}[0]{z_base}, 2, '... the foot on the base top (z 2)';

# a floating block above a 45 deg ramp: the grid finds the ramp within the foot radius, higher than on the
# support's axis; the foot goes down to the ramp under the axis, not left in air (the lying maze cover)
{
    my @v = ([0,0,0],[20,0,0],[20,20,0],[0,20,0],[0,0,2],[20,0,22],[20,20,22],[0,20,2]);
    my @f = ([0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]);
    write_stl("$T/ramp.stl", (map { [map { $v[$_] } @$_] } @f), box_tris(4, 4, 30, 10, 10, 32));
}
$r = sup("$T/ramp.stl", route_max_mm => 0);   # standing on the ramp (routing would take them around it)
ok $r->{info}{island} >= 1 && $r->{info}{on_part} == $r->{info}{points}, "ramp: $r->{info}{points} island supports on the ramp";
is $r->{check}{islands}, 0, '... no islands (no foot in air)';
ok !grep({ abs($_->{z_base} - (2 + $_->{x})) > 1e-6 } @{ $r->{points} }), '... every foot on the ramp under its axis'
    or diag explain [map { [$_->{x}, $_->{z_base}] } @{ $r->{points} }];

# routing: a slab half over a low step and half over the plate; supports over the step go down at 45 deg around
# it to the plate where they can, instead of standing on it
write_stl("$T/step.stl", box_tris(0, 0, 0, 10, 10, 3), box_tris(5, 0, 8, 15, 10, 10));
my $r0 = sup("$T/step.stl", route_max_mm => 0);
$r = sup("$T/step.stl", out => "$T/step_sup.stl");
ok $r0->{info}{on_part} >= 4, "step: without routing $r0->{info}{on_part} supports stand on the step";
ok $r->{info}{routed} >= 3 && $r->{info}{on_part} < $r0->{info}{on_part}, "... with routing $r->{info}{routed} go around it, $r->{info}{on_part} still stand on it";
is $r->{info}{points}, $r0->{info}{points}, '... the same tips';
is $r->{check}{islands}, 0, '... no islands';
cmp_ok $r->{check}{unsupported_mm2}, '<', 2 * $r->{info}{cell_mm} ** 2, '... nothing left past the cantilever limit';
is $r->{info}{touch_part} + $r->{info}{through_part}, 0, '... none touches or crosses the part';
my @k = grep { $_->{knee} } @{ $r->{points} };
ok !(grep { my $p = $_; my ($x, $y) = @{ $p->{knee} }; $x > -1 && $x < 11 && $y > -1 && $y < 11 } @k), '... every knee clear of the step';
ok !(grep { my $p = $_; my $h = sqrt(($p->{knee}[0] - $p->{x}) ** 2 + ($p->{knee}[1] - $p->{y}) ** 2);
            abs(($p->{z_top} - 2.0 - $p->{knee}[2]) - $h) > 1e-6 } @k), '... each at 45 deg from below its tip cone';
my $h2 = sha("$T/step_sup.stl");
sup("$T/step.stl", out => "$T/step_sup2.stl");
is sha("$T/step_sup2.stl"), $h2, '... byte-identical on a second run';

# a thin flange with air above it, next to a plate that starts one layer higher and reaches 8 mm from a wall:
# tips next to the flange would stand on it with no gap and are not built; the cells around them still get
# tips (they were counted as covered, which left a 4 mm cantilever on the tilted maze cover)
write_stl("$T/flange.stl", box_tris(8, 0, 0, 9, 8, 6), box_tris(1, 0, 5.3, 8, 8, 6), box_tris(0, 0, 4.9, 1, 8, 5.3));
$r = sup("$T/flange.stl", cell_mm => 0.5);
ok $r->{info}{points} > 0, "flange: $r->{info}{points} supports";
is $r->{check}{unsupported_mm2}, 0, '... no cantilever left past the limit' or diag explain $r->{check};
is $r->{check}{islands}, 0, '... no islands';

# lifted on a raft: tips under the whole bottom, the raft is the base
$r = sup("$T/cube.stl", lift_mm => 5, out => "$T/cube_raft.stl");
ok $r->{info}{base} > 0, "lifted cube: $r->{info}{base} base supports";
ok $r->{info}{raft_mm2} > 100, '... on a raft';
is $r->{info}{lift_mm}, 5, '... lifted 5 mm';
is $r->{check}{islands}, 0, '... no islands';
ok $r->{check}{base_area_mm2} > 100, '... the raft is the base';
my $mi = STLSlicer::mesh_info("$T/cube_raft.stl");
is sprintf('%.2f', $mi->{min}[2]), '0.00', '... the raft on the plate';
cmp_ok $mi->{max}[2], '>', 14.99, '... the part above it';
# the raft's edge slopes in at 45 deg (raft_chamfer_mm, default 1): full size on the plate, 1 mm in at its top
sub max_x_at ($stl, $z) {
    open my $f, '<:raw', $stl or die "$stl: $!"; read $f, my $h, 84;
    my $mx;
    for (1 .. unpack 'V', substr($h, 80)) {
        read $f, my $t, 50; my @v = unpack 'f<12', $t;
        for my $k (0 .. 2) { my ($x, $vz) = @v[3 + 3 * $k, 5 + 3 * $k]; $mx = $x if abs($vz - $z) < 1e-4 && (!defined $mx || $x > $mx) }
    }
    $mx
}
my ($x0, $x1) = (max_x_at("$T/cube_raft.stl", 0), max_x_at("$T/cube_raft.stl", 1));
is sprintf('%.2f', $x0 - $x1), '1.00', "... the raft's edge comes in 1 mm from the plate to its top (chamfer)";
sup("$T/cube.stl", lift_mm => 5, raft_chamfer_mm => 0, out => "$T/cube_raft0.stl");
is sprintf('%.2f', max_x_at("$T/cube_raft0.stl", 1)), sprintf('%.2f', $x0), '... and is straight with raft_chamfer_mm 0';

# peel load: more tips on the raft when asked
my $few = $r->{info}{points};
$r = sup("$T/cube.stl", lift_mm => 5, min_tips => $few + 5);
is $r->{info}{peel}, 5, 'min_tips adds peel supports to reach the count';

# the cup as given (open top, sealed bottom) traps nothing; turned over it does; lifted it drains
write_stl("$T/cup.stl",
    box_tris(0, 0, 0, 20, 20, 2), box_tris(0, 0, 0, 2, 20, 12), box_tris(18, 0, 0, 20, 20, 12),
    box_tris(0, 0, 0, 20, 2, 12), box_tris(0, 18, 0, 20, 20, 12));
my $flip = [1, 0, 0, 0, -1, 0, 0, 0, -1];
$r = STLSlicer::_supports("$T/cup.stl", $flip, {}, {}, undef);
cmp_ok $r->{check}{trapped_mm3}, '>', 1000, 'cup upside down on the plate traps resin';
$r = STLSlicer::_supports("$T/cup.stl", $flip, { lift_mm => 5 }, {}, undef);
cmp_ok $r->{check}{trapped_mm3}, '<', 100, '... lifted on supports it drains';
is $r->{check}{islands}, 0, '... and is held';

# for_part: on the plate first, lifted when that is not clean
my $an = STLSlicer::Orient::analyse("$T/cup.stl", $p);
my ($down) = grep { $_->{flags}{needs_drains} } @{ $an->{candidates} };
ok $down, "a cup candidate that traps resin ($down->{id})";
my $s = STLSlicer::Prepare::part("$T/cup.stl", $down, $p, "$T/cup_sup.stl", supports => 'auto');
ok $s->{clean}, '... supports or drain holes make it clean' or diag explain $s->{tried};
ok $s->{drains} && @{ $s->{drains}{holes} }, '... with a drain hole in the side' or diag explain $s;
is $s->{tried}[0]{lift_mm}, 0, '... on the plate first';

# tree: supports to the plate close together share a trunk (each goes in at 45 deg below its tip)
write_stl("$T/shelf.stl", box_tris(0, 0, 0, 4, 30, 20), box_tris(0, 0, 20, 30, 30, 22));
my $t0 = sup("$T/shelf.stl", out => "$T/shelf0.stl");
my $t6 = sup("$T/shelf.stl", merge_mm => 6, out => "$T/shelf6.stl");
is $t0->{info}{trunks}, 0, 'tree: none without merge_mm';
ok $t6->{info}{trunks} > 0, "with merge_mm 6: $t6->{info}{merged} of $t6->{info}{points} supports in $t6->{info}{trunks} trunks";
is $t6->{info}{points}, $t0->{info}{points}, '... the same tips';
ok $t6->{info}{merged} <= 4 * $t6->{info}{trunks}, '... at most 4 to a trunk';
is $t6->{check}{unsupported_mm2}, 0, '... nothing unsupported';
is $t6->{check}{islands}, 0, '... no islands';
is $t6->{info}{touch_part} + $t6->{info}{through_part}, 0, '... no rod or trunk near the part';
my ($v0, $v6) = map { STLSlicer::mesh_info($_)->{volume_mm3} - 4200 } "$T/shelf0.stl", "$T/shelf6.stl";
cmp_ok $v6, '<', $v0 * 0.8, sprintf('... %.0f mm3 of supports instead of %.0f', $v6, $v0);
sup("$T/shelf.stl", merge_mm => 6, out => "$T/shelf6b.stl");
is sha("$T/shelf6b.stl"), sha("$T/shelf6.stl"), '... byte-identical on a second run';
my $tw = sup("$T/shelf.stl", merge_mm => 6, tip_d_mm => 0.8);
is $tw->{info}{trunks}, 0, '... none when two tips carry more than one shaft (0.8 mm tips on a 1 mm shaft)';

# tree, second level: trunks whose axes are close join again in pairs on a thicker column
write_stl("$T/wshelf.stl", box_tris(0, 0, 0, 4, 60, 30), box_tris(0, 0, 30, 40, 60, 32));
my $w1 = sup("$T/wshelf.stl", merge_mm => 6, out => "$T/wshelf1.stl");
my $w2 = sup("$T/wshelf.stl", merge_mm => 6, merge_levels => 2, merge2_mm => 9, out => "$T/wshelf2.stl");
is $w1->{info}{trunks2}, 0, 'one level: no trunk joins another';
cmp_ok $w2->{info}{trunks2}, '>', 5, "two levels: $w2->{info}{trunks2} pairs of the $w2->{info}{trunks} trunks join";
is $w2->{info}{points}, $w1->{info}{points}, '... the same tips';
is $w2->{check}{islands}, 0, '... no islands (every joined column is built)';
is $w2->{check}{unsupported_mm2}, 0, '... nothing unsupported';
is $w2->{info}{touch_part} + $w2->{info}{through_part}, 0, '... no rod or column near the part';
my $wv = STLSlicer::mesh_info("$T/wshelf.stl")->{volume_mm3};
my ($u1, $u2) = map { STLSlicer::mesh_info($_)->{volume_mm3} - $wv } "$T/wshelf1.stl", "$T/wshelf2.stl";
cmp_ok $u2, '<', $u1 * 0.95, sprintf('... %.0f mm3 of supports instead of %.0f', $u2, $u1);
my ($jp) = grep { $_->{joint} } @{ $w2->{points} };
ok $jp && $jp->{joint}[2] < $jp->{turn_z} && $jp->{turn_z} < $jp->{knee}[2], '... a joined trunk turns below its knees and goes down to the joint';
sup("$T/wshelf.stl", merge_mm => 6, merge_levels => 2, merge2_mm => 9, out => "$T/wshelf2b.stl");
is sha("$T/wshelf2b.stl"), sha("$T/wshelf2.stl"), '... byte-identical on a second run';

# the peel load of a lifted part: wider tips first (up to tip_d_max_mm), then more of them
write_stl("$T/c20.stl", box_tris(0, 0, 0, 20, 20, 20));
my %pk;
for my $load (400, 2000, 6000) {
    my $c = { id => 'c0', rotate => [0, 0, 0], flags => { weak_base => 1 }, metrics => { peak_load_mm2 => $load } };
    $pk{$load} = STLSlicer::Prepare::part("$T/c20.stl", $c, $p, "$T/c20_$load.stl", supports => 'auto')->{supports};
}
is $pk{400}{tip_d_mm}, 0.4, 'peel load: a small load keeps 0.4 mm tips';
ok !exists $pk{400}{tip_d_from_mm}, '... and says nothing about it';
is $pk{2000}{tip_d_mm}, 0.45, '... a larger one widens them to 0.45 mm';
is $pk{2000}{tip_d_from_mm}, 0.4, '... from 0.4 mm';
is $pk{2000}{by_reason}{peel}, 0, '... so no tips are added for it';
is $pk{6000}{tip_d_mm}, 0.6, '... a much larger one stops at tip_d_max_mm';
ok $pk{6000}{by_reason}{peel} > 0, "... and adds $pk{6000}{by_reason}{peel} tips for the rest";
ok $pk{6000}{points} * 3.14159265358979 * 0.3 ** 2 >= 6000 * 0.002 - 1e-9, '... enough tip area for the load';

# tips on a cosmetic side: the touched face faces the side and lies in the outer half toward it
write_stl("$T/c20.stl", box_tris(0, 0, 0, 20, 20, 20));
my @tp = ({ x => 19.9, y => 10, z_top => 10, n_top => [1, 0, 0] },          # on +x
          { x => 19, y => 4, z_top => 10, n_top => [0.6, 0, -0.8] },         # a facet facing +x and down
          { x => 11, y => 10, z_top => 5, n_top => [1, 0, 0] },              # an inner lip near the middle
          { x => 19.9, y => 10, z_top => 0, n_top => [0, 0, -1] },           # the bottom
          { x => 19.9, y => 10, z_top => 10, n_top => [1, 0, 0], internal => 1 },
          { x => 1, y => 10, z_top => 10, n_top => [-1, 0, 0] });            # on -x
my $I = [1, 0, 0, 0, 1, 0, 0, 0, 1];
is_deeply STLSlicer::Prepare::cosmetic_tips("$T/c20.stl", $I, \@tp, ['+x', '+z']), { '+x' => 2 }, 'cosmetic tips: two on +x, none on the lip, bottom or inside';
is_deeply STLSlicer::Prepare::cosmetic_tips("$T/c20.stl", $I, \@tp, [[-1, 0, 0]]), { '[-1,0,0]' => 1 }, '... a side given as a vector';
is_deeply STLSlicer::Prepare::cosmetic_tips("$T/c20.stl", $I, \@tp, []), {}, '... none without cosmetic sides';
# turned: the frame of the points is the rotated one; the sides are the model's
my $R = STLSlicer::Plate::rotation_matrix([0, 90, 0]);
my $mv = sub ($v) { [map { my $i = $_; $R->[3 * $i] * $v->[0] + $R->[3 * $i + 1] * $v->[1] + $R->[3 * $i + 2] * $v->[2] } 0 .. 2] };
my $z0 = STLSlicer::mesh_info("$T/c20.stl", $R)->{min}[2];
my @rp = map { my $q = $mv->([$_->{x}, $_->{y}, $_->{z_top}]); +{ %$_, x => $q->[0], y => $q->[1], z_top => $q->[2] - $z0, n_top => $mv->($_->{n_top}) } } @tp;
is_deeply STLSlicer::Prepare::cosmetic_tips("$T/c20.stl", $R, \@rp, ['+x']), { '+x' => 2 }, '... the same when the part is turned';

remove_tree($T);
done_testing;
