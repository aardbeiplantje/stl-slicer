package STLSlicer::Prepare;
# What one part needs to print in its chosen orientation (PLAN.md §5.4, §5.5):
# hollowing (M5), supports (M4) and drain holes (M5).
#
# The engine (_prepare: src/hollow.c, src/support.c) builds them and checks the
# result with the same measures as the orientation step. This module decides:
#   - hollow: 'yes', 'no', or 'auto' = when the cavity saves at least
#     $HOLLOW_MIN_ML and a quarter of the resin (the offer is always computed,
#     so the report can show solid against hollow);
#   - supports: only when the orientation needs them, or the hollow's inner
#     roof does; on the plate first, lifted on a raft when that is not clean;
#   - drain holes: for every closed cavity (the hollow, or a void in the model,
#     or resin sealed against the plate); openings that already drain count.
# The prepared part is a binary STL in the job dir (plate frame), plus the
# holes as cylinders that the slicer cuts. Deterministic.
use v5.36;
use JSON::PP ();
use POSIX ();
use STLSlicer;
use STLSlicer::Orient;
use STLSlicer::Plate;

our $HOLLOW_MIN_ML = 10;      # auto: hollow only when it saves this much ...
our $HOLLOW_MIN_FRACTION = 0.25;   # ... and this share of the part's resin

# support defaults; a resin profile may override any of them under "supports"
our %SUP = (
    lift_mm        => 5.0,    # when lifted: part bottom above the plate
    raft_mm        => 1.0,
    raft_margin_mm => 2.0,
    raft_chamfer_mm => 1.0,  # the raft's edge slopes in at 45 deg, so a scraper gets under it
    tip_d_mm       => 0.4,    # contact diameter on the part
    clear_mm       => 0.3,    # gap a support keeps from the part away from its tip
    tip_len_mm     => 2.0,
    tip_depth_mm   => 0.2,
    shaft_d_mm     => 1.0,
    base_d_mm      => 3.0,
    base_len_mm    => 1.0,
    route_max_mm   => 10.0,
    merge_mm       => 6.0,    # tree: supports to the raft or plate this close share a trunk (up to 4; 0 = never)
    merge_levels   => 2,      # tree: trunks join again in pairs (1 = one level)
    merge2_mm      => 9.0,    # ... when their axes are this close   # a support with no straight way down goes aside at 45 deg up to this far (0 = stand on the part)
    cantilever_mm  => 3.0,    # the same limit as the orientation flags
    slope_deg      => 25,     # overhangs shallower than this over 2 mm get supports (the calibration plate's row D)
    # peel load (lifted parts hang on their tips): total tip area >= this x the
    # peak peel area (solid + cups). 0.002 = peel ~0.01 N/mm2, x2 safety, over a
    # green-state strength of ~10 N/mm2: a first guess for the calibration loop
    tip_area_per_load => 0.002,
    # a lifted part that needs more tips for its peel load gets wider tips first (PLAN 5.5), up to this
    tip_d_max_mm => 0.6,
);
our %HOLLOW = (wall_mm => 2.0, min_cavity_ml => 1.0, lattice_mm => 0, lattice_d_mm => 1.5,
               lattice_roof_mm => 0);   # resin profile: "hollow"; lattice_roof_mm 0 = half the strut, < 0 = every strut
our %DRAIN = (hole_d_mm => 3.0, min_ml => 0.5);         # resin profile: "drains"

sub _opts ($def, $prof) {
    my %o = %$def;
    for my $k (sort keys %{ $prof // {} }) { $o{$k} = $prof->{$k} + 0 if exists $def->{$k} }
    return \%o;
}
sub support_options ($params) { _opts(\%SUP, $params->{supports}) }

sub _r1 ($v) { 0 + sprintf('%.1f', $v) }
sub _max0 ($v) { $v > 0 ? $v : 0 }
sub _r2 ($v) { 0 + sprintf('%.2f', $v) }
sub _r4 ($v) { my $x = 0 + sprintf('%.4f', $v); $x == 0 ? 0 : $x }

# the hollow offer for a part in an orientation: { solid_ml, hollow_ml, cavity_ml, wall_mm, worth }
sub hollow_offer ($stl, $cand, $params) {
    my $h = _opts(\%HOLLOW, $params->{hollow});
    my $rot = STLSlicer::Plate::rotation_matrix($cand->{rotate});
    my $r = STLSlicer::_prepare($stl, $rot, { hollow => $h }, {}, undef);
    my $solid = $r->{hollow}{solid_mm3} / 1000;
    my $cav = $r->{hollow}{cavity_mm3} / 1000;
    return { solid_ml => _r2($solid), hollow_ml => _r2($solid - $cav), cavity_ml => _r2($cav), wall_mm => $h->{wall_mm},
             cavities => $r->{hollow}{cavities},
             worth => ($cav >= $HOLLOW_MIN_ML && $cav >= $HOLLOW_MIN_FRACTION * $solid) ? 1 : 0 };
}

# prepare $stl turned by the candidate $cand; writes $out_stl when anything is
# needed, else returns undef (the part is sliced as it is).
#   hollow => 0|1, supports => 'auto'|'none'|'presupported'
# cosmetic sides in the plate frame (R d): [{ name, plate => [x, y, z] }]
sub cosmetic_frame ($rot, $cosmetic) {
    return [] unless $cosmetic && @$cosmetic;
    my $dirs = STLSlicer::Orient::cosmetic_dirs($cosmetic);
    return [map {
        my $d = $dirs->[$_];
        { name => (ref $cosmetic->[$_] ? JSON::PP->new->canonical->encode($cosmetic->[$_]) : $cosmetic->[$_]),
          plate => [map { my $i = $_; 0 + sprintf('%.9f', $rot->[3 * $i] * $d->[0] + $rot->[3 * $i + 1] * $d->[1] + $rot->[3 * $i + 2] * $d->[2]) } 0 .. 2] }
    } 0 .. $#$dirs];
}

# support tips on a cosmetic side: the face a tip touches faces that side (within 60 deg) and lies in the outer half
# toward that side (past half the way from the centre of the bounding box to its face), so an inner wall or lip
# facing the same way does not count; internal tips leave no visible mark
sub cosmetic_tips ($stl, $rot, $points, $cosmetic) {
    return {} unless $cosmetic && @$cosmetic && $points && @$points;
    my $dirs = STLSlicer::Orient::cosmetic_dirs($cosmetic);
    my $src = STLSlicer::mesh_info($stl);
    my @c = map { ($src->{min}[$_] + $src->{max}[$_]) / 2 } 0 .. 2;
    my @h = map { ($src->{max}[$_] - $src->{min}[$_]) / 2 } 0 .. 2;
    my $z0 = STLSlicer::mesh_info($stl, $rot)->{min}[2];
    my $back = sub ($v) { [map { my $i = $_; $rot->[$i] * $v->[0] + $rot->[3 + $i] * $v->[1] + $rot->[6 + $i] * $v->[2] } 0 .. 2] };   # R^T v
    my %n;
    for my $t (@$points) {
        next if $t->{internal} || !$t->{n_top} || !grep { $_ != 0 } @{ $t->{n_top} };
        my $nv = $back->($t->{n_top});
        my $pv = $back->([$t->{x}, $t->{y}, $t->{z_top} + $z0]);
        for my $k (0 .. $#$dirs) {
            my $d = $dirs->[$k];
            next unless $nv->[0] * $d->[0] + $nv->[1] * $d->[1] + $nv->[2] * $d->[2] > 0.5;
            my $reach = abs($d->[0]) * $h[0] + abs($d->[1]) * $h[1] + abs($d->[2]) * $h[2];   # centre to the box face along d
            next unless ($pv->[0] - $c[0]) * $d->[0] + ($pv->[1] - $c[1]) * $d->[1] + ($pv->[2] - $c[2]) * $d->[2] > $reach / 2;
            my $name = ref $cosmetic->[$k] ? JSON::PP->new->canonical->encode($cosmetic->[$k]) : $cosmetic->[$k];
            $n{$name}++;
            last;
        }
    }
    return \%n;
}

# the holes of a _prepare result: where, which way, the cosmetic side it goes through, and whether it vents a cup
sub _holes ($r, $avoid) {
    my $k = 0;
    return [map {
        my $c = $_; my @d = map { $c->[3 + $_] - $c->[$_] } 0 .. 2;
        my ($ax) = sort { abs($d[$b]) <=> abs($d[$a]) || $a <=> $b } 0 .. 2;
        my @e = (0, 0, 0); $e[$ax] = $d[$ax] > 0 ? 1 : -1;
        my ($on) = map { $_->{name} } grep { $_->{plate}[0] * $e[0] + $_->{plate}[1] * $e[1] + $_->{plate}[2] * $e[2] > 0.5 } @$avoid;
        my $cup = ($r->{drains}{cup_cut} // [])->[$k++];
        { at => [map { _r1($_) } @$c[0 .. 2]], d_mm => _r2(2 * $c->[6]),
          dir => ($d[$ax] > 0 ? '+' : '-') . (qw(x y z))[$ax], (defined $on ? (cosmetic => $on) : ()), ($cup ? (vents_cup => 1) : ()) }
    } @{ $r->{cuts} }];
}

# M11 proposal for a part of the user's own design: a hole at the floor of each suction cup of this orientation
# (air that, while a layer prints, is open only toward the vat), off the cosmetic sides where it can be. A dry run
# on the part as oriented, on the plate; when accepted, Prepare::part cuts them on the part as printed
our $CUP_MIN_MM2 = 100;
sub cup_vents ($stl, $cand, $params, $cosmetic = undef) {
    my $rot = STLSlicer::Plate::rotation_matrix($cand->{rotate});
    my $avoid = cosmetic_frame($rot, $cosmetic);
    my $do = _opts(\%DRAIN, $params->{drains});
    my $r = STLSlicer::_prepare($stl, $rot, { drains => { %$do, cups => 1, min_cup_mm2 => $CUP_MIN_MM2, (@$avoid ? (avoid => [map { $_->{plate} } @$avoid]) : ()) } },
                                STLSlicer::Orient::_engine({ supports => support_options($params) }), undef);
    my @holes = grep { $_->{vents_cup} } @{ _holes($r, $avoid) };
    return { holes => \@holes, cups => $r->{drains}{cups}, max_cup_mm2 => _r1($r->{check}{max_cup_mm2}) };
}

# M11 proposal for a part of the user's own design: a flat cut at the bottom of this orientation, so that it stands
# on the plate without supports (a round or pointed bottom: a small base, or the shallow start of a curve that needs
# tips). The smallest of @FLAT_MM that makes the orientation printable as it is, at most $FLAT_MAX_FRAC of the height
# and $FLAT_MAX_VOL of the volume; never one that cuts into closed air of the design (that would open a cavity
# onto the plate). A dry run on the part as oriented; when accepted, Prepare::part cuts it on the part as printed
our @FLAT_MM = (0.2, 0.5, 1, 1.5, 2, 3);
our ($FLAT_MAX_FRAC, $FLAT_MAX_VOL) = (0.1, 0.05);
sub _change_run ($stl, $rot, $params, %ch) {
    my $do = _opts(\%DRAIN, $params->{drains});
    return STLSlicer::_prepare($stl, $rot, { drains => $do, _change_opts($params, %ch) },
                               STLSlicer::Orient::_engine({ supports => support_options($params) }), undef);
}
sub _flat_run ($stl, $rot, $params, $mm) { _change_run($stl, $rot, $params, flat_mm => $mm) }
# the _prepare options of the accepted changes: flat_mm, chamfer (1 = on)
our $CHAMFER_MAX_DEPTH_MM = 10;
sub _change_opts ($params, %ch) {
    return (($ch{flat_mm} ? (flat_mm => $ch{flat_mm}) : ()),
            ($ch{chamfer} ? (chamfer => { min_depth_mm => support_options($params)->{cantilever_mm}, max_depth_mm => $CHAMFER_MAX_DEPTH_MM }) : ()));
}

sub flat_offer ($stl, $cand, $params) {
    my $f = $cand->{flags};
    return undef unless $f->{needs_supports} || $f->{weak_base};
    my $rot = STLSlicer::Plate::rotation_matrix($cand->{rotate});
    my $r0 = _flat_run($stl, $rot, $params, 0);
    my ($h, $v) = ($r0->{size}[2], $r0->{volume_mm3});
    for my $mm (@FLAT_MM) {
        last if $mm > $FLAT_MAX_FRAC * $h;
        my $r = _flat_run($stl, $rot, $params, $mm);
        last if $r->{flat}{removed_mm3} > $FLAT_MAX_VOL * $v;
        last if $r->{drains}{enclosed} < $r0->{drains}{enclosed};          # it reached closed air: deeper does too
        my $j = STLSlicer::Orient::judge_as($r->{check}, $cand, $params);
        next if $j->{flags}{needs_supports} || $j->{flags}{weak_base};
        return { flat_mm => $mm, removed_ml => _r2($r->{flat}{removed_mm3} / 1000),
                 removed_pct => _r1(100 * $r->{flat}{removed_mm3} / $v),
                 base_mm2 => { before => _r1($r0->{check}{base_area_mm2}), after => _r1($r->{check}{base_area_mm2}) },
                 height_mm => { before => _r2($h), after => _r2($r->{size}[2]) },
                 score => $j->{score}, flags => $j->{flags}, metrics => { %{ STLSlicer::Orient::metrics_out($r->{check}) }, side_hole_mm => $cand->{metrics}{side_hole_mm} // 0 } };
    }
    return undef;
}

# M11 proposal: chamfers under the flat overhangs of this orientation that need supports (Engine ss_chamfer_fill:
# 45 deg fills that hang off a wall, deeper than the cantilever limit and at most $CHAMFER_MAX_DEPTH_MM; never one
# that bridges onto solid below, so slots, holes and cavities stay open, nor one to the plate). Offered when the part
# then prints with no supports. A dry run on the part as oriented; when accepted, Prepare::part adds them
sub chamfer_offer ($stl, $cand, $params) {
    return undef unless $cand->{flags}{needs_supports};
    my $rot = STLSlicer::Plate::rotation_matrix($cand->{rotate});
    my $r = _change_run($stl, $rot, $params, chamfer => 1);
    my $ci = $r->{chamfer};
    return undef unless $ci->{kept};
    my $j = STLSlicer::Orient::judge_as($r->{check}, $cand, $params);
    return undef if $j->{flags}{needs_supports} || $j->{flags}{weak_base};
    my $v = $r->{hollow}{part_mm3} - $ci->{added_mm3};
    return { pieces => $ci->{kept}, added_ml => _r2($ci->{added_mm3} / 1000), added_pct => _r1(100 * $ci->{added_mm3} / ($v > 0 ? $v : 1)),
             max_depth_mm => _r2($ci->{max_depth_mm}),
             left => { map { ($_ => $ci->{$_}) } qw(bridging to_plate floating shallow deep) },
             cantilever_mm => { before => $cand->{metrics}{max_cantilever_mm}, after => _r1($r->{check}{max_cantilever_mm}) },
             score => $j->{score}, flags => $j->{flags} };
}

# lattice (M5) for a hollow part: yes, no, or auto (tried when the plan without it needs at least $LATTICE_MIN
# internal supports, kept when it is clean too); the spacing is the resin's hollow.lattice_mm, else $LATTICE_MM.
# When the lattice plan still needs internal supports (a wide flat roof between struts), denser spacings
# (@LATTICE_DENSER times the spacing, at least $LATTICE_MIN_MM) are tried; the clean one with the fewest
# internal supports is kept (less resin on a tie)
our ($LATTICE_MM, $LATTICE_MIN, $LATTICE_MIN_MM) = (10, 20, 4);
our @LATTICE_DENSER = (0.7, 0.5);
sub _lattice ($stl, $cand, $params, $out_stl, $mm, %o) {
    my $l = _part($stl, $cand, $params, $out_stl, %o, lattice_mm => $mm);
    return $l unless $l && $l->{clean} && $l->{supports} && $l->{supports}{internal} > 0;
    my ($best, $tried) = ($l, [{ lattice_mm => $mm, internal => $l->{supports}{internal}, resin_ml => $l->{resin_ml} }]);
    my $last = $l;
    for my $f (@LATTICE_DENSER) {
        my $d = 0 + sprintf('%.1f', $mm * $f);
        last if $d < $LATTICE_MIN_MM;
        my $t = _part($stl, $cand, $params, $out_stl, %o, lattice_mm => $d);
        $last = $t;
        next unless $t;
        push @$tried, { lattice_mm => $d, clean => $t->{clean} ? 1 : 0, internal => $t->{supports} ? $t->{supports}{internal} : 0, resin_ml => $t->{resin_ml} };
        next unless $t->{clean};
        my ($ni, $nb) = ($t->{supports} ? $t->{supports}{internal} : 0, $best->{supports}{internal});
        $best = $t if $ni < $nb || ($ni == $nb && $t->{resin_ml} < $best->{resin_ml});
        last if $ni == 0;
    }
    # the file on disk is the last plan's: plan the kept one again if it was not the last
    $best = _part($stl, $cand, $params, $out_stl, %o, lattice_mm => $best->{hollow}{lattice_mm}) if $best != $last;
    $best->{hollow}{lattice_from_mm} = $mm if $best->{hollow}{lattice_mm} != $mm;
    $best->{hollow}{lattice_tried} = $tried;
    return $best;
}

sub part ($stl, $cand, $params, $out_stl, %o) {
    # an accepted flat (M11): the part as cut is judged again, so supports are planned for what the cut leaves
    if ($o{flat_mm} || $o{chamfer}) {
        my $r = _change_run($stl, STLSlicer::Plate::rotation_matrix($cand->{rotate}), $params, flat_mm => $o{flat_mm}, chamfer => $o{chamfer});
        $cand = { %$cand, flags => STLSlicer::Orient::judge_as($r->{check}, $cand, $params)->{flags},
                   metrics => { %{ STLSlicer::Orient::metrics_out($r->{check}) }, side_hole_mm => $cand->{metrics}{side_hole_mm} // 0 } };
    }
    my $want = $o{lattice} // 'auto';
    my $hl = _opts(\%HOLLOW, $params->{hollow});
    my $mm = $hl->{lattice_mm} > 0 ? $hl->{lattice_mm} : $LATTICE_MM;
    return _part($stl, $cand, $params, $out_stl, %o, lattice_mm => 0) if !$o{hollow} || $want eq 'no';
    return _lattice($stl, $cand, $params, $out_stl, $mm, %o) if $want eq 'yes';
    my $s = _part($stl, $cand, $params, $out_stl, %o, lattice_mm => 0);
    my $n = $s && $s->{supports} ? $s->{supports}{internal} : 0;
    return $s unless $s && $n >= $LATTICE_MIN;
    my $l = _lattice($stl, $cand, $params, $out_stl, $mm, %o);
    my $offer = { tried => 1, internal_without => $n, internal_with => $l->{supports} ? $l->{supports}{internal} : 0,
                  resin_ml_without => $s->{resin_ml}, resin_ml_with => $l->{resin_ml}, clean_with => $l->{clean} };
    if ($l->{clean} || !$s->{clean}) { $l->{lattice_offer} = { %$offer, chosen => 1 }; return $l }
    # the lattice plan was not clean: plan without it again (the file on disk is the last plan's)
    $s = _part($stl, $cand, $params, $out_stl, %o, lattice_mm => 0);
    $s->{lattice_offer} = { %$offer, chosen => 0 };
    return $s;
}

sub _part ($stl, $cand, $params, $out_stl, %o) {
    my $hollow = $o{hollow} ? 1 : 0;
    my $supports = $o{supports} // 'auto';
    my $f = $cand->{flags};
    my $need_sup = $supports eq 'auto' && ($f->{needs_supports} || $f->{weak_base} || $f->{needs_drains} || $hollow);
    my $drains = $hollow || $f->{needs_drains} || $o{vent_cups};
    return undef unless $need_sup || $hollow || $drains || $o{flat_mm} || $o{chamfer};
    my $so = support_options($params);
    my $ho = { %{ _opts(\%HOLLOW, $params->{hollow}) }, lattice_mm => $o{lattice_mm} // 0 };
    # the lattice follows the roof: struts that end on a wall (solid within half a strut of their top end in
    # their last layer) or under a steep roof hold nothing and are left out
    $ho->{lattice_roof_mm} = $ho->{lattice_roof_mm} < 0 ? 0 : $ho->{lattice_roof_mm} > 0 ? $ho->{lattice_roof_mm} : $ho->{lattice_d_mm} / 2;
    my $do = _opts(\%DRAIN, $params->{drains});
    my $rot = STLSlicer::Plate::rotation_matrix($cand->{rotate});
    # cosmetic sides turned into the plate frame: drain holes do not leave through them unless they must
    my $avoid = cosmetic_frame($rot, $o{cosmetic});
    # long shallow overhangs only get tips when they are over the flag limit (the whistle printed with 474 mm2)
    my $slope = ($cand->{metrics}{shallow_mm2} // 0) >= $STLSlicer::Orient::T{shallow_mm2} ? $so->{slope_deg} : 0;
    my @lifts = !$need_sup ? (0) : $f->{weak_base} ? ($so->{lift_mm}) : (0, $so->{lift_mm});
    my $vol0 = STLSlicer::mesh_info($stl, $rot)->{volume_mm3};
    my ($best, @tried);
    for my $lift (@lifts) {
        my %opt;
        %opt = _change_opts($params, flat_mm => $o{flat_mm}, chamfer => $o{chamfer});
        $opt{hollow} = $ho if $hollow;
        $opt{drains} = { %$do, (@$avoid ? (avoid => [map { $_->{plate} } @$avoid]) : ()),
                         ($o{vent_cups} ? (cups => 1, min_cup_mm2 => $CUP_MIN_MM2) : ()) } if $drains;
        # lifted, the peel load hangs on the tips on the raft: when the plan has to add tips for it, plan again with
        # the tips it needs anyway made wide enough to carry it (up to tip_d_max_mm, in 0.05 mm steps), so fewer
        # are added; more points only for what is left
        my $need_mm2 = ($cand->{metrics}{peak_load_mm2} // 0) * $so->{tip_area_per_load};
        my ($tip_d, $tip_base, $r) = ($so->{tip_d_mm});
        my ($slope_l, $widened) = ($slope, 0);
        for my $pass (1 .. 3) {
            if ($need_sup) {
                my %s = (%$so, lift_mm => $lift, slope_deg => $slope_l, tip_d_mm => $tip_d);
                delete @s{qw(tip_area_per_load tip_d_max_mm)};
                $s{min_tips} = POSIX::ceil($need_mm2 / (3.14159265358979 * ($tip_d / 2) ** 2) - 1e-9) if $lift > 0;
                $opt{supports} = \%s;
            }
            $r = STLSlicer::_prepare($stl, $rot, \%opt, STLSlicer::Orient::_engine({ supports => $so }), $out_stl);
            # the solid part had no long shallow overhangs, but the hollow one has (a cavity roof, the lattice's)
            if ($need_sup && !$slope_l && ($r->{check}{shallow_mm2} // 0) >= $STLSlicer::Orient::T{shallow_mm2}) { $slope_l = $so->{slope_deg}; next }
            last unless $need_sup && $lift > 0 && !$widened && ($r->{info}{peel} // 0) > 0;
            $widened = 1;
            my $held = $r->{info}{points} - $r->{info}{on_part} - $r->{info}{peel};
            last if $held <= 0;
            my $d = POSIX::ceil(2 * sqrt($need_mm2 / (3.14159265358979 * $held)) / 0.05 - 1e-9) * 0.05;
            $d = $so->{tip_d_max_mm} if $d > $so->{tip_d_max_mm};
            last if $d <= $tip_d + 1e-9;
            ($tip_base, $tip_d) = ($tip_d, 0 + sprintf('%.2f', $d));
        }
        my $j = STLSlicer::Orient::judge_as($r->{check}, $cand, $params);
        my $clean = !$j->{flags}{needs_supports} && !$j->{flags}{needs_drains} && !$j->{flags}{weak_base};
        my $i = $r->{info};
        my $res = {
            clean => $clean ? 1 : 0,
            check => { flags => $j->{flags}, risks => $j->{risks}, hours => $j->{hours}, metrics => { %{ STLSlicer::Orient::metrics_out($r->{check}) }, side_hole_mm => $cand->{metrics}{side_hole_mm} // 0 } },
            stl => $out_stl,
            cuts => [map { [map { _r4($_) } @$_] } @{ $r->{cuts} }],
            resin_ml => _r2(($r->{cured_mm3} // $r->{volume_mm3}) / 1000),   # as cured: overlapping shells once
        };
        if ($need_sup) {
            my $part_ml = $r->{hollow}{part_mm3} / 1000;
            $res->{supports} = {
                lift_mm => _r2($i->{lift_mm}), points => $i->{points},
                by_reason => { map { ($_ => $i->{$_}) } qw(island cantilever shallow base peel) },
                on_part => $i->{on_part} - $i->{internal}, internal => $i->{internal}, routed => $i->{routed} // 0,
                trunks => $i->{trunks} // 0, merged => $i->{merged} // 0, trunks2 => $i->{trunks2} // 0,
                raft_mm2 => _r1($i->{raft_mm2}), cell_mm => _r2($i->{cell_mm}),
                support_ml => _r2(_max0(($r->{cured_mm3} // $r->{volume_mm3}) / 1000 - $part_ml)),
                tip_d_mm => $tip_d, (defined $tip_base ? (tip_d_from_mm => $tip_base) : ()),
                ($i->{lift_mm} > 0 && $i->{raft_mm2} > 0
                    ? (raft_chamfer_mm => _r2((sort { $a <=> $b } map { $_ > 0 ? $_ : 0 } @$so{qw(raft_chamfer_mm raft_mm raft_margin_mm)})[0])) : ()),
                contacts => { snapped => $i->{snapped}, max_snap_mm => _r2($i->{max_snap_mm}),
                              no_contact => $i->{no_contact}, through_part => $i->{through_part}, touch_part => $i->{touch_part} },
            };
            my $ct = cosmetic_tips($stl, $rot, $r->{points}, $o{cosmetic});
            $res->{supports}{cosmetic_tips} = $ct if %$ct;
        }
        if ($hollow) {
            $res->{hollow} = { wall_mm => $ho->{wall_mm}, cavities => $r->{hollow}{cavities}, cavity_ml => _r2($r->{hollow}{cavity_mm3} / 1000),
                               solid_ml => _r2(($o{flat_mm} || $o{chamfer} ? $r->{hollow}{solid_mm3} : $vol0) / 1000), part_ml => _r2($r->{hollow}{part_mm3} / 1000),
                               ($ho->{lattice_mm} > 0 ? (lattice_mm => $ho->{lattice_mm}, lattice_d_mm => $ho->{lattice_d_mm},
                                                         lattice_ml => _r2(($r->{hollow}{lattice_mm3} // 0) / 1000),
                                                         ($ho->{lattice_roof_mm} > 0 ? (lattice_roof_mm => $ho->{lattice_roof_mm},
                                                             lattice_struts => $r->{hollow}{lattice_kept}, lattice_struts_of => $r->{hollow}{lattice_runs}) : ())) : ()) };
        }
        $res->{flat} = { mm => $o{flat_mm}, removed_ml => _r2($r->{flat}{removed_mm3} / 1000) } if $o{flat_mm};
        $res->{chamfer} = { pieces => $r->{chamfer}{kept}, added_ml => _r2($r->{chamfer}{added_mm3} / 1000) } if $o{chamfer};
        if ($drains) {
            $res->{drains} = { enclosed => $r->{drains}{enclosed}, enclosed_ml => _r2($r->{drains}{enclosed_mm3} / 1000), holes => _holes($r, $avoid),
                               pockets => $r->{drains}{pockets} // 0, hang_ml => _r2(($r->{drains}{hang_mm3} // 0) / 1000),
                               ($o{vent_cups} ? (cups => $r->{drains}{cups}) : ()) };
        }
        push @tried, { lift_mm => $need_sup ? _r2($i->{lift_mm}) : 0, clean => $res->{clean},
                       flags => { map { ($_ => $j->{flags}{$_}) } qw(needs_supports needs_drains weak_base) } };
        $best = $res;
        last if $clean;
    }
    # the file on disk is the last attempt's, which is the one returned
    $best->{tried} = \@tried;
    return $best;
}

1;
