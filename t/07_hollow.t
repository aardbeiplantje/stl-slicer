use v5.36;
use Test::More;
use lib 'blib/lib', 'blib/arch', 'lib', 't/lib';
use File::Path qw(make_path remove_tree);
use Digest::SHA;
use STLSlicer;
use STLSlicer::Profile;
use STLSlicer::Orient;
use STLSlicer::Prepare;
use TestSTL qw(box_tris write_stl sphere_tris read_stl_tris);

# hollowing and drain holes (M5 v0)
my $T = 't/tmp7'; remove_tree($T); make_path($T);
my $p = STLSlicer::Profile->new(dir => 'profiles')->params('elegoo-saturn-4', 'default', 0.03);
$p->{created} = '2026-12-22T00:00:00Z';
sub sha ($f) { Digest::SHA->new(256)->addfile($f, 'b')->hexdigest }

write_stl("$T/cube.stl", box_tris(0, 0, 0, 30, 30, 30));
my $r = STLSlicer::_prepare("$T/cube.stl", undef, { hollow => { wall_mm => 2 } }, {}, undef);
my $cav = $r->{hollow}{cavity_mm3} / 1000;
ok $cav > 16 && $cav < 19.5, sprintf('a 30 mm cube with 2 mm walls: cavity %.1f ml (26^3 = 17.6)', $cav);
is $r->{hollow}{cavities}, 1, '... one cavity';
cmp_ok $r->{check}{trapped_mm3} / 1000, '>', 16, '... closed: the check sees it as trapped resin';
cmp_ok abs($r->{volume_mm3} / 1000 - (27 - $cav)), '<', 0.01, '... the mesh volume is the walls only';

# with drain holes: open
$r = STLSlicer::_prepare("$T/cube.stl", undef, { hollow => { wall_mm => 2 }, drains => {} }, {}, "$T/cube_h.stl");
is $r->{drains}{enclosed}, 1, 'drains: one closed cavity';
is scalar @{ $r->{cuts} }, 2, '... a drain and a vent';
my ($dr, $vt) = @{ $r->{cuts} };
cmp_ok $dr->[2], '<', 4, '... the drain low (on the cavity floor)';
cmp_ok $vt->[2], '>', 26, '... the vent high (under the roof)';
ok abs($dr->[2] - $dr->[5]) < 1e-9, '... both through a side wall (horizontal: the plate seals the bottom)';
is $dr->[6], 1.5, '... 3 mm across';
cmp_ok $r->{check}{trapped_mm3} / 1000, '<', 0.05, '... no resin trapped after';
my $h1 = sha("$T/cube_h.stl");
STLSlicer::_prepare("$T/cube.stl", undef, { hollow => { wall_mm => 2 }, drains => {} }, {}, "$T/cube_h2.stl");
is sha("$T/cube_h2.stl"), $h1, '... byte-identical on a second run';

# an even wall: the cavity surface follows the wall depth between the cells
# (a 60 mm sphere hollows on 0.52 mm cells; the voxel faces it had before
# gave a 2 mm wall of 1.35 to 2.39 mm)
write_stl("$T/ball.stl", sphere_tris(0, 0, 30, 30));
my $nball = () = sphere_tris(0, 0, 30, 30);
my $rb = STLSlicer::_prepare("$T/ball.stl", undef, { hollow => { wall_mm => 2 } }, {}, "$T/ball_h.stl");
my @cavt = read_stl_tris("$T/ball_h.stl");
splice @cavt, 0, $nball;                 # the cavity's triangles follow the part's
my @wall = sort { $a <=> $b } map { my $t = $_; map { 30 - sqrt($_->[0] ** 2 + $_->[1] ** 2 + ($_->[2] - 30) ** 2) } @$t } @cavt;
my $mean = 0; $mean += $_ for @wall; $mean /= @wall;
ok @wall > 1000 && $wall[0] > 1.8 && $wall[-1] < 2.35, sprintf('sphere: the 2 mm wall is %.2f to %.2f mm (mean %.2f) on %.2f mm cells', $wall[0], $wall[-1], $mean, $rb->{hollow}{cell_mm});
cmp_ok abs($rb->{volume_mm3} / 1000 - (STLSlicer::mesh_info("$T/ball.stl")->{volume_mm3} - $rb->{hollow}{cavity_mm3}) / 1000), '<', 0.001,
    '... cavity_mm3 is what the shell takes out';
cmp_ok abs($rb->{cured_mm3} - $rb->{volume_mm3}) / $rb->{volume_mm3}, '<', 0.02, sprintf('... the shell is closed: sliced %.0f mm3, mesh %.0f mm3', $rb->{cured_mm3}, $rb->{volume_mm3});

# pockets while it hangs from the plate (gravity along +z after printing): two
# hollow towers on a hollow base: the vent serves one tower top, the other
# tower's top gets its own hole
write_stl("$T/u.stl", box_tris(0, 0, 0, 60, 20, 10), box_tris(0, 0, 10, 20, 20, 40), box_tris(40, 0, 10, 60, 20, 35));
my $ru = STLSlicer::_prepare("$T/u.stl", undef, { hollow => { wall_mm => 2 }, drains => {} }, {}, undef);
is $ru->{drains}{holes}, 3, 'two towers: a drain, a vent and one more hole';
is $ru->{drains}{pockets}, 1, '... the third for the pocket in the lower tower';
cmp_ok abs($ru->{cuts}[2][2] - 31.6), '<', 0.5, sprintf('... at the top of that tower (z %.1f)', $ru->{cuts}[2][2]);
cmp_ok $ru->{drains}{hang_mm3}, '<', 1, '... nothing stays while it hangs';
is $r->{drains}{pockets}, 0, 'a box cavity drains through its vent: no pocket hole';

# the slicer cuts the holes: pixels in a layer at the drain's height
my $st = STLSlicer::_slice_parts("$T/cube.goo", $p, [{ stl => "$T/cube_h.stl", place => { at_x => 100, at_y => 60 }, cuts => $r->{cuts} }]);
cmp_ok abs($st->{volume_mm3} / 1000 - $r->{volume_mm3} / 1000), '<', 0.3, sprintf('sliced resin %.2f ml matches the walls', $st->{volume_mm3} / 1000);
my $px = sub ($x, $y, $z) {     # part-frame mm -> pixel value
    my $L = STLSlicer::goo_layer("$T/cube.goo", int($z / 0.03));
    my $cx = (100 - 15 + $x) / ($p->{size_x} / $L->{w}); my $cy = (60 - 15 + $y) / ($p->{size_y} / $L->{h});
    $cx = $L->{w} - $cx if $p->{flip_cols}; $cy = $L->{h} - $cy if $p->{flip_rows};
    return ord substr($L->{pixels}, int($cy) * $L->{w} + int($cx), 1);
};
my $wx = ($dr->[0] + $dr->[3]) / 2 > 15 ? 29 : 1;   # the wall the drain goes through
is $px->($wx, $dr->[1], $dr->[2]), 0, '... the hole is open in the wall';
is $px->($wx, $dr->[1] + 3, $dr->[2]), 255, '... the wall beside it is solid';
is $px->(15, 15, $dr->[2]), 0, '... the cavity is empty';
is $px->(15, 15, 1), 255, '... the floor is solid';

# a closed void in the model (no hollowing): drain holes, no supports needed for a small void
write_stl("$T/void.stl", box_tris(0, 0, 0, 20, 20, 20), box_tris(5, 5, 5, 15, 15, 15, 1));
my $an = STLSlicer::Orient::analyse("$T/void.stl", $p);
my $c0 = (grep { $_->{id} eq 'c0' } @{ $an->{candidates} })[0];
ok $c0->{flags}{needs_drains}, 'a closed void needs drains';
my $s = STLSlicer::Prepare::part("$T/void.stl", $c0, $p, "$T/void_p.stl", supports => 'auto');
ok $s->{clean}, '... drain holes make it clean' or diag explain $s->{tried};
ok $s->{drains} && @{ $s->{drains}{holes} } >= 1, '... with ' . scalar(@{ $s->{drains}{holes} // [] }) . ' hole(s)';

# an open cup needs no holes: its opening already drains
write_stl("$T/cup.stl",
    box_tris(0, 0, 0, 20, 20, 2), box_tris(0, 0, 0, 2, 20, 12), box_tris(18, 0, 0, 20, 20, 12),
    box_tris(0, 0, 0, 20, 2, 12), box_tris(0, 18, 0, 20, 20, 12));
$r = STLSlicer::_prepare("$T/cup.stl", undef, { drains => {} }, {}, undef);
is scalar @{ $r->{cuts} }, 0, 'an open cup gets no holes (its opening drains)';

# the offer and the auto rule
my $o = STLSlicer::Prepare::hollow_offer("$T/cube.stl", { rotate => [0, 0, 0] }, $p);
ok $o->{worth}, "the cube: hollow is worth it ($o->{cavity_ml} ml of $o->{solid_ml})";
$o = STLSlicer::Prepare::hollow_offer("$T/cup.stl", { rotate => [0, 0, 0] }, $p);
is $o->{cavities}, 0, 'the thin cup: nothing to hollow';
ok !$o->{worth}, '... not worth it';

# hollow on the plate: the inner roof gets supports inside, they leave no mark
my $cube_c = (grep { $_->{id} eq 'c0' } @{ STLSlicer::Orient::analyse("$T/cube.stl", $p)->{candidates} })[0];
$s = STLSlicer::Prepare::part("$T/cube.stl", $cube_c, $p, "$T/cube_p.stl", hollow => 1, supports => "auto", lattice => "no");
ok $s->{clean}, 'hollow cube on the plate: clean' or diag explain $s->{tried};
is $s->{supports}{lift_mm}, 0, '... stays on the plate';
cmp_ok $s->{supports}{internal}, '>', 0, "... $s->{supports}{internal} supports inside hold the inner roof";
is $s->{supports}{on_part}, 0, '... none leaves a visible mark';
is scalar @{ $s->{drains}{holes} }, 2, '... two holes';
my @d0 = map { $_->{dir} } @{ $s->{drains}{holes} };
ok !(grep { defined $_->{cosmetic} } @{ $s->{drains}{holes} }), "... through @d0, no cosmetic side named";

# cosmetic sides: holes leave another way; when every way is cosmetic, they still drain and say where
$s = STLSlicer::Prepare::part("$T/cube.stl", $cube_c, $p, "$T/cube_c.stl", hollow => 1, supports => 'auto', cosmetic => [@d0]);
my @d1 = map { $_->{dir} } @{ $s->{drains}{holes} };
is scalar @d1, 2, "with @d0 cosmetic: still two holes (@d1)";
ok !(grep { my $x = $_; grep { $_ eq $x } @d0 } @d1), '... not through those sides';
ok !(grep { defined $_->{cosmetic} } @{ $s->{drains}{holes} }), '... none on a cosmetic side';
$s = STLSlicer::Prepare::part("$T/cube.stl", $cube_c, $p, "$T/cube_c2.stl", hollow => 1, supports => 'auto', cosmetic => ['+x', '-x', '+y', '-y']);
ok $s->{clean}, 'all four sides cosmetic: still clean (the resin must get out)';
my ($dh) = grep { $_->{dir} ne '+z' } @{ $s->{drains}{holes} };
ok $dh && defined $dh->{cosmetic} && $dh->{cosmetic} eq $dh->{dir}, "... the drain goes through $dh->{dir} and says so";
my ($vh) = grep { $_->{at}[2] > 20 } @{ $s->{drains}{holes} };
is $vh && $vh->{dir}, '+z', '... the vent goes up through the top instead of a side';
$s = STLSlicer::Prepare::part("$T/cube.stl", $cube_c, $p, "$T/cube_n.stl", hollow => 1, supports => 'none');
ok !$s->{clean}, 'hollow with supports none: the inner roof is not held';
ok $s->{check}{flags}{needs_supports}, '... it needs supports';

# the lattice: struts at 55 deg hold the inner roof instead of supports inside
my $sn = STLSlicer::Prepare::part("$T/cube.stl", $cube_c, $p, "$T/cube_ln.stl", hollow => 1, supports => 'auto', lattice => 'no');
my $sl = STLSlicer::Prepare::part("$T/cube.stl", $cube_c, $p, "$T/cube_ly.stl", hollow => 1, supports => 'auto', lattice => 'yes');
ok $sl->{clean}, 'lattice yes: clean' or diag explain $sl->{tried};
cmp_ok $sl->{supports}{internal}, '<', $sn->{supports}{internal}, "... $sl->{supports}{internal} supports inside instead of $sn->{supports}{internal}";
cmp_ok $sl->{hollow}{lattice_ml}, '>', 0, "... the lattice is $sl->{hollow}{lattice_ml} ml";
is $sl->{hollow}{lattice_mm}, $STLSlicer::Prepare::LATTICE_MM, "... on a $sl->{hollow}{lattice_mm} mm grid";
ok !$sn->{hollow}{lattice_mm}, 'lattice no: none';
my $sa = STLSlicer::Prepare::part("$T/cube.stl", $cube_c, $p, "$T/cube_la.stl", hollow => 1, supports => 'auto');
ok $sa->{lattice_offer} && $sa->{lattice_offer}{tried}, 'lattice auto: tried';
is !!$sa->{lattice_offer}{chosen}, !!($sa->{hollow}{lattice_mm}), '... the offer says what was chosen';
is $sa->{lattice_offer}{internal_without}, $sn->{supports}{internal}, '... and how many supports it saves';
STLSlicer::Prepare::part("$T/cube.stl", $cube_c, $p, "$T/cube_ly2.stl", hollow => 1, supports => 'auto', lattice => 'yes');
is sha("$T/cube_ly2.stl"), sha("$T/cube_ly.stl"), '... byte-identical on a second run';

# a wide flat roof: on the 10 mm grid the roof between struts still needs
# internal supports, so a denser grid is tried and kept when it needs none
write_stl("$T/slab.stl", box_tris(0, 0, 0, 100, 70, 15));
my $slab_c = (grep { $_->{id} eq 'c0' } @{ STLSlicer::Orient::analyse("$T/slab.stl", $p)->{candidates} })[0];
my $sd = STLSlicer::Prepare::part("$T/slab.stl", $slab_c, $p, "$T/slab_l.stl", hollow => 1, supports => 'auto', lattice => 'yes');
ok $sd->{clean}, 'wide flat roof: clean';
is $sd->{hollow}{lattice_mm}, 7, "... on a 7 mm grid" or diag explain { h => $sd->{hollow}, i => $sd->{supports}{internal}, tried => $sd->{tried} };
is $sd->{hollow}{lattice_from_mm}, 10, '... instead of 10 mm';
cmp_ok $sd->{hollow}{lattice_tried}[0]{internal}, '>', 0, "... where the roof needed $sd->{hollow}{lattice_tried}[0]{internal} internal supports";
is $sd->{supports}{internal}, 0, '... now none';
is $sd->{resin_ml}, $sd->{hollow}{lattice_tried}[-1]{resin_ml}, '... the file is the kept plan';

# the lattice follows the roof: struts that end on a wall hold nothing and are left out
my $pf = { %$p, hollow => { %{ $p->{hollow} // {} }, lattice_roof_mm => -1 } };
my $sf = STLSlicer::Prepare::part("$T/cube.stl", $cube_c, $pf, "$T/cube_lf.stl", hollow => 1, supports => 'auto', lattice => 'yes');
ok !exists $sf->{hollow}{lattice_struts}, 'lattice_roof_mm -1: every strut';
my $h = $sl->{hollow};
ok $h->{lattice_struts} > 0 && $h->{lattice_struts} < $h->{lattice_struts_of}, "following the roof: $h->{lattice_struts} of $h->{lattice_struts_of} struts kept";
cmp_ok $h->{lattice_ml}, '<', $sf->{hollow}{lattice_ml}, "... $h->{lattice_ml} ml of lattice instead of $sf->{hollow}{lattice_ml}";
cmp_ok $sl->{supports}{internal}, '<=', $sf->{supports}{internal} + 2, "... and about as few supports inside ($sl->{supports}{internal}, $sf->{supports}{internal} with every strut)";

# a thin rod at 45 deg (1.5 mm, 0.5 mm steps) next to a pillar is steep, not a shallow overhang, though it moves more
# than its width over the window (the pillar was the nearest solid both layers had)
write_stl("$T/rod.stl", box_tris(0, 0, 0, 30, 10, 1), box_tris(26, 4, 1, 28, 6, 16), map { box_tris(2 + 0.5 * $_, 4, 1 + 0.5 * $_, 3.5 + 0.5 * $_, 5.5, 1.5 + 0.5 * $_) } 0 .. 29);
my $ra = STLSlicer::Orient::analyse("$T/rod.stl", $p);
my ($rc) = grep { $_->{id} eq 'c0' } @{ $ra->{candidates} };
is $rc->{metrics}{shallow_mm2}, 0, 'a 45 deg rod is no shallow overhang';

remove_tree($T);
done_testing;
