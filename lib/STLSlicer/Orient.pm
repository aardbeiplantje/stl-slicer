package STLSlicer::Orient;
# Orientation candidates and scoring (PLAN.md §5.3, M3).
#
# The engine (src/orient.c) measures each candidate: islands, suction cups,
# trapped resin, peel load, overhang and ceiling areas, base area, height.
# This module makes the candidate list, turns the numbers into flags and a
# score, and picks a default. Everything is deterministic. The chat model in
# aicli may pick another candidate (by id) after looking at the renders; the
# numbers stay the engine's.
use v5.36;
use POSIX qw(ceil);
use STLSlicer;
use STLSlicer::Plate;
use STLSlicer::Openings;
use JSON::PP ();

# Score weights (lower score = better). Initial values, to be calibrated
# by the calibration loop (PLAN.md §8.4). Units are in the names.
our %W = (
    per_hour            => 10,     # print time
    supports_base       => 40,     # any support at all (removal marks, resin, time)
    per_island_mm2      => 0.2,
    per_overhang_mm2    => 0.05,   # only when supports are needed
    per_trapped_ml      => 20,     # resin with no way out (needs drains, M5)
    per_ceiling_mm2     => 0.02,   # near-flat down-facing faces
    per_peak_load_mm2   => 0.005,  # solid + cup pulled at one peel
    per_cup_ml          => 0.05,   # cup area x height
    weak_base           => 20,     # standing part with a small base for its load
    per_shallow_mm2     => 0.01,   # shallow overhang (any amount)
    per_base_pocket_mm2 => 0.02,   # roof over a pocket within 1 mm of the plate
    per_stair_mm3       => 0.1,    # layer steps on sloped faces (stair_mm2 x layer / 2)
    per_side_hole_mm    => 1.0,    # length of small holes printed across the layers (x sin of the tilt)
);
our $HOLE_PREF_D_MM = 3;   # holes up to this wide print round and open only along z: their ceiling sags otherwise
# Flag thresholds
our %T = (
    island_mm2   => 1.0,    # islands smaller than this (or 2 cells) are grid noise
    unsupported_mm2 => 2.0, # new solid beyond the cantilever limit (or 2 cells)
    shallow_mm2  => 1000,   # overhang shallower than 25 deg over 2 mm (the whistle printed with 474)
    trapped_ml   => 1.0,
    ceiling_mm2  => 100,
    cup_mm2      => 500,
    weak_base    => 0.10,   # base area < this x peak load
);

sub _r1 ($v) { 0 + sprintf('%.1f', $v) }
sub _r2 ($v) { 0 + sprintf('%.2f', $v) }

# rotate [rx, ry, 0] (degrees, X then Y) that turns model direction $d down (to -z)
sub angles_for_down ($d) {
    my ($x, $y, $z) = @$d;
    my $rho = sqrt($y * $y + $z * $z);
    my $rx = $rho > 1e-12 ? atan2(-$y, -$z) : 0;
    my $ry = atan2($x, $rho);
    my @a = map { my $v = $_ * 45 / atan2(1, 1); $v = 0 + sprintf('%.1f', $v); $v = 0 if $v == 0; $v = 180 if $v == -180; $v } $rx, $ry;
    return [$a[0], $a[1], 0];
}

# the model direction a rotation turns down: R^T (0, 0, -1)
sub down_of ($rot) { [map { -$_ } @$rot[6, 7, 8]] }

sub _stair_mm3 ($m, $p) { ($m->{stair_mm2} // 0) * ($p->{layer_mm} || 0.05) / 2 }

sub _seconds_per_layer ($p) {
    my $m = $p->{normal} // {};
    my $t = ($p->{exposure_s} // 2.6) + ($m->{before_lift_s} // 1) + ($m->{after_lift_s} // 0) + ($m->{after_retract_s} // 1);
    my $mv = sub ($mm, $speed) { $speed && $speed > 0 && $mm > 0 ? $mm / $speed * 60 : 0 };
    $t += $mv->($m->{lift_mm} // 3, $m->{lift_speed} // 60);
    $t += $mv->(($m->{lift2_mm} // 4) - ($m->{lift_mm} // 3), $m->{lift2_speed} // 180);
    $t += $mv->(($m->{retract_mm} // 4) - ($m->{retract2_mm} // 3), $m->{retract_speed} // 180);
    $t += $mv->($m->{retract2_mm} // 3, $m->{retract2_speed} // 60);
    return $t;
}

# candidate rotations for one mesh: [ { id, rotate, source, label } ]
our $SPHERE_N = 48;        # directions spread evenly over the sphere (golden spiral)
our $SPHERE_APART_DEG = 15; # ... each kept only this far from every candidate before it
our $REFINE_TOP = 3;        # the best this many are tried again ...
our $REFINE_DEG = 8;        # ... tilted this much more and less about x and y

sub _deg ($v) { my $r = 0 + sprintf('%.1f', $v); $r = 0 if $r == 0; $r -= 360 while $r > 180; $r += 360 while $r <= -180; $r }

# a candidate list with add($rot, $source, $label, $apart_deg): a rotation whose down direction lies within
# $apart_deg of one already there is left out
sub _list (@c) {
    my $add = sub ($rot, $source, $label, $apart = 1) {
        my $m = STLSlicer::Plate::rotation_matrix($rot);
        my $d = down_of($m);
        my $lim = cos($apart * atan2(1, 1) / 45);
        for my $o (@c) {
            my $dot = $d->[0] * $o->{down}[0] + $d->[1] * $o->{down}[1] + $d->[2] * $o->{down}[2];
            return 0 if $dot > $lim;
        }
        push @c, { rotate => $rot, matrix => $m, down => $d, source => $source, label => $label };
        return 1;
    };
    return (\@c, $add);
}

sub candidates ($stl) {
    my ($c, $add) = _list();
    my @c;
    $add->([0, 0, 0], 'as-is', 'as given in the file');
    my %axis = ('+z' => [0, 0, 1], '+x' => [1, 0, 0], '-x' => [-1, 0, 0], '+y' => [0, 1, 0], '-y' => [0, -1, 0]);
    for my $k ('+z', '+x', '-x', '+y', '-y') {
        $add->(angles_for_down($axis{$k}), 'axis', "model $k side down");
    }
    my $ff = STLSlicer::flat_faces($stl, 6);
    my $n = 0;
    for my $f (@$ff) {
        $n++;
        $add->(angles_for_down($f->{dir}), 'flat', sprintf("flat face %d down (%.0f mm2 on the plate)", $n, $f->{contact_mm2}));
    }
    for my $base ([0, 0, 0], angles_for_down([0, 0, 1])) {
        my $bl = $base->[0] || $base->[1] ? 'upside down, ' : '';
        for my $t (30, -30, 45, -45) {
            $add->([$base->[0] + $t, $base->[1], 0], 'tilt', "${bl}tilted $t deg about x");
            $add->([$base->[0], $base->[1] + $t, 0], 'tilt', "${bl}tilted $t deg about y");
        }
    }
    # the rest of the sphere, so no direction is more than about 15 deg from a candidate
    my $ga = 4 * atan2(1, 1) * (3 - sqrt(5));
    for my $k (0 .. $SPHERE_N - 1) {
        my $z = 1 - (2 * $k + 1) / $SPHERE_N; my $r = sqrt(1 - $z * $z);
        my $d = [map { 0 + sprintf('%.6f', $_) } $r * cos($ga * $k), $r * sin($ga * $k), $z];
        my $rot = angles_for_down($d);
        $add->($rot, 'sphere', "tilted $rot->[0] deg about x, $rot->[1] about y", $SPHERE_APART_DEG);
    }
    @c = @$c;
    $c[$_]{id} = "c$_" for 0 .. $#c;
    return \@c;
}

# more candidates near the best ones: each tilted REFINE_DEG more and less about x and y
sub refine ($cands, $scored) {
    my ($c, $add) = _list(@$cands);
    my %by = map { $_->{id} => $_ } @$cands;
    my $n = @$cands;
    for my $b (@$scored[0 .. ($#$scored < $REFINE_TOP - 1 ? $#$scored : $REFINE_TOP - 1)]) {
        my $r = $by{ $b->{id} }{rotate};
        for my $t ([$REFINE_DEG, 0], [-$REFINE_DEG, 0], [0, $REFINE_DEG], [0, -$REFINE_DEG]) {
            my $rot = [_deg($r->[0] + $t->[0]), _deg($r->[1] + $t->[1]), 0];
            $add->($rot, 'refined', sprintf('%s tilted %+g deg about %s', $b->{id}, $t->[0] || $t->[1], $t->[0] ? 'x' : 'y'), $REFINE_DEG / 2);
        }
    }
    my @new = @$c[$n .. $#$c];
    $new[$_]{id} = 'c' . ($n + $_) for 0 .. $#new;
    return \@new;
}

# flags, risks and score for one engine result
sub judge ($m, $params) {
    my $cell2 = $m->{cell_mm} ** 2;
    my $isl_min = $T{island_mm2} > 2 * $cell2 ? $T{island_mm2} : 2 * $cell2;
    my $layers = ceil($m->{height_mm} / ($params->{layer_mm} || 0.05) - 1e-9);
    my $hours = $layers * _seconds_per_layer($params) / 3600;
    my %f = (
        needs_supports => ($m->{island_mm2} >= $isl_min
                           || $m->{unsupported_mm2} >= ($T{unsupported_mm2} > 2 * $cell2 ? $T{unsupported_mm2} : 2 * $cell2)
                           || $m->{shallow_mm2} >= $T{shallow_mm2}) ? 1 : 0,
        needs_drains   => $m->{trapped_mm3} / 1000 >= $T{trapped_ml} ? 1 : 0,
        large_ceiling  => $m->{ceiling_mm2} >= $T{ceiling_mm2} ? 1 : 0,
        suction        => $m->{max_cup_mm2} >= $T{cup_mm2} ? 1 : 0,
    );
    $f{weak_base} = (!$f{needs_supports} && $m->{base_area_mm2} < $T{weak_base} * $m->{peak_load_mm2}) ? 1 : 0;
    my @risks;
    push @risks, sprintf("%d island(s), %.1f mm2, first at z %.1f mm: needs supports", $m->{islands}, $m->{island_mm2},
        $m->{island_list}[0]{z_mm} // 0) if $f{needs_supports} && $m->{island_mm2} >= $isl_min;
    push @risks, sprintf("%.0f mm2 of overhang reaches more than the cantilever limit (up to %.1f mm) past the layer below: needs supports",
        $m->{unsupported_mm2}, $m->{max_cantilever_mm}) if $f{needs_supports} && $m->{unsupported_mm2} > 0;
    push @risks, sprintf("%.0f mm2 of overhang is shallower than %g deg: needs supports", $m->{shallow_mm2}, ($params->{supports} // {})->{slope_deg} // 25)
        if $m->{shallow_mm2} >= $T{shallow_mm2};
    push @risks, sprintf("%.1f ml of resin is trapped with no way out (cavity closed toward the vat): needs drain holes", $m->{trapped_mm3} / 1000)
        if $f{needs_drains};
    push @risks, sprintf("%.0f mm2 of near-flat ceilings print over open space", $m->{ceiling_mm2}) if $f{large_ceiling};
    push @risks, sprintf("a %.0f mm2 pocket under the part is roofed within 1 mm of the plate (it holds liquid resin)", $m->{base_pocket_mm2})
        if $m->{base_pocket_mm2} >= 10;
    push @risks, sprintf("suction cup of up to %.0f mm2 at z %.1f mm (z %.1f..%.1f), pulled at each peel", $m->{max_cup_mm2}, $m->{max_cup_z_mm},
        $m->{cup_z0_mm}, $m->{cup_z1_mm}) if $f{suction};
    push @risks, sprintf("base of %.0f mm2 cannot hold a peel load of up to %.0f mm2: needs supports", $m->{base_area_mm2}, $m->{peak_load_mm2}) if $f{weak_base};
    my $s = $W{per_hour} * $hours
          + (($f{needs_supports} || $f{weak_base}) ? $W{supports_base} + $W{per_island_mm2} * ($m->{island_mm2} + $m->{unsupported_mm2}) + $W{per_overhang_mm2} * $m->{overhang_mm2} : 0)
          + $W{per_trapped_ml} * $m->{trapped_mm3} / 1000
          + $W{per_ceiling_mm2} * $m->{ceiling_mm2}
          + $W{per_peak_load_mm2} * $m->{peak_load_mm2}
          + $W{per_cup_ml} * $m->{cup_mm3} / 1000
          + $W{per_base_pocket_mm2} * $m->{base_pocket_mm2}
          + $W{per_shallow_mm2} * $m->{shallow_mm2}
          + $W{per_stair_mm3} * _stair_mm3($m, $params)
          + $W{per_side_hole_mm} * ($m->{side_hole_mm} // 0)
          + ($f{weak_base} ? $W{weak_base} : 0);
    return { flags => \%f, risks => \@risks, score => _r1($s), layers => $layers, hours => _r2($hours),
             printable_now => (!$f{needs_supports} && !$f{needs_drains} && !$f{weak_base}) ? 1 : 0 };
}

sub metrics_out ($m) {
    return {
        height_mm => _r2($m->{height_mm}), footprint_mm => [_r1($m->{size_x}), _r1($m->{size_y})],
        base_area_mm2 => _r1($m->{base_area_mm2}), max_solid_mm2 => _r1($m->{max_solid_mm2}),
        overhang_mm2 => _r1($m->{overhang_mm2}), ceiling_mm2 => _r1($m->{ceiling_mm2}), stair_mm2 => _r1($m->{stair_mm2} // 0),
        side_hole_mm => _r1($m->{side_hole_mm} // 0),
        islands => $m->{islands}, island_mm2 => _r1($m->{island_mm2}),
        unsupported_mm2 => _r1($m->{unsupported_mm2}), max_cantilever_mm => _r2($m->{max_cantilever_mm}),
        base_pocket_mm2 => _r1($m->{base_pocket_mm2}), shallow_mm2 => _r1($m->{shallow_mm2}),
        island_list => [map { { z_mm => _r1($_->{z_mm}), area_mm2 => _r2($_->{area_mm2}), at_mm => [_r1($_->{x_mm}), _r1($_->{y_mm})] } }
                        @{ $m->{island_list} }[0 .. ($#{ $m->{island_list} } < 4 ? $#{ $m->{island_list} } : 4)]],
        max_cup_mm2 => _r1($m->{max_cup_mm2}), cup_z_mm => [_r1($m->{cup_z0_mm}), _r1($m->{cup_z1_mm})],
        cup_ml => _r2($m->{cup_mm3} / 1000),
        peak_load_mm2 => _r1($m->{peak_load_mm2}), peak_load_z_mm => _r1($m->{peak_load_z_mm}),
        trapped_ml => _r2($m->{trapped_mm3} / 1000),
    };
}

# evaluate one fixed rotation (matrix or undef): { metrics, flags, risks, score, ... }
# engine options from the resin: a calibrated cantilever limit and shallowest overhang replace the defaults
sub _engine ($params) {
    my $s = $params->{supports} // {};
    return { map { defined $s->{$_} ? ($_ => $s->{$_}) : () } qw(cantilever_mm slope_deg) };
}

# the small holes of a mesh (model frame, along x, y or z) that orientation should keep upright
sub holes ($stl) {
    my %ax = (x => [1, 0, 0], y => [0, 1, 0], z => [0, 0, 1]);
    return [map { { axis => $ax{ $_->{axis} }, length_mm => $_->{length_mm}, d_mm => $_->{d_mm} } } @{ STLSlicer::Openings::find($stl, undef, $HOLE_PREF_D_MM) }];
}

# length of those holes times the sine of their tilt from z when direction $down is turned down
sub side_hole_mm ($holes, $down) {
    my $s = 0;
    for my $h (@$holes) {
        my $c = $h->{axis}[0] * $down->[0] + $h->{axis}[1] * $down->[1] + $h->{axis}[2] * $down->[2];
        my $q = 1 - $c * $c;
        $s += $h->{length_mm} * sqrt($q > 0 ? $q : 0);
    }
    return 0 + sprintf('%.2f', $s);
}

# judge a part changed in its orientation (flat, chamfer, supports): the holes stay as the candidate had them
sub judge_as ($check, $cand, $params) {
    return judge({ %$check, side_hole_mm => ($cand->{metrics} // {})->{side_hole_mm} // 0 }, $params);
}

sub evaluate ($stl, $matrix, $params, %o) {
    my $m = STLSlicer::_orient($stl, [$matrix], $o{engine} // _engine($params))->[0];
    $m->{side_hole_mm} = side_hole_mm(holes($stl), $matrix ? down_of($matrix) : [0, 0, -1]);
    my $j = judge($m, $params);
    return { %$j, metrics => metrics_out($m), cell_mm => $m->{cell_mm} };
}

# analyse all candidates; sorted by score (ties by id order)
sub analyse ($stl, $params, %o) {
    my $c = candidates($stl);
    my $eng = { %{ $o{engine} // _engine($params) }, threads => $params->{threads} // 4 };   # as Profile: 4 unless STL2GOO_THREADS says otherwise
    my @out;
    my $holes = holes($stl);
    my $run = sub ($list) {
        my $res = STLSlicer::_orient($stl, [map { $_->{matrix} } @$list], $eng);
        for my $i (0 .. $#$list) {
            my $e = $list->[$i];
            $res->[$i]{side_hole_mm} = side_hole_mm($holes, $e->{down});
            my $j = judge($res->[$i], $params);
            push @out, { id => $e->{id}, rotate => $e->{rotate}, source => $e->{source}, label => $e->{label},
                         down => [map { _r2($_) + 0 } @{ $e->{down} }], %$j, metrics => metrics_out($res->[$i]), _n => 0 + substr($e->{id}, 1) };
        }
        @out = sort { $a->{score} <=> $b->{score} || $a->{_n} <=> $b->{_n} } @out;
        return $res;
    };
    my $res = $run->($c);
    my $more = refine($c, \@out);
    $run->($more) if @$more;
    delete $_->{_n} for @out;
    my ($now) = grep { $_->{printable_now} } @out;
    return { stl => $stl, cell_mm => $res->[0]{cell_mm}, candidates => \@out, best => $out[0]{id},
             best_printable_now => $now ? $now->{id} : undef, weights => {%W}, thresholds => {%T} };
}

# pick a candidate: 'auto' = best printable without supports or drains; with
# supports => 1 and none such, the best that needs supports (see the code);
# 'cN' = that candidate. Dies with { reason, options }.
our %SIDES = ('+x' => [1, 0, 0], '-x' => [-1, 0, 0], '+y' => [0, 1, 0], '-y' => [0, -1, 0], '+z' => [0, 0, 1], '-z' => [0, 0, -1]);
our $COSMETIC_DEG = 60;   # a cosmetic side may not face within this angle of straight down

# cosmetic sides: names (+x, -z, ...) or [x, y, z] vectors in model coordinates
sub cosmetic_dirs ($list) {
    return [] unless defined $list;
    die { reason => "cosmetic must be a list of sides (+x, -x, +y, -y, +z, -z) or [x, y, z] vectors", options => [sort keys %SIDES] }
        unless ref $list eq 'ARRAY';
    my @d;
    for my $c (@$list) {
        if (!ref $c && $SIDES{$c}) { push @d, $SIDES{$c}; next }
        if (ref $c eq 'ARRAY' && @$c == 3 && !grep { !defined || ref || !m/\A-?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?\z/ } @$c) {
            my $l = sqrt($c->[0] ** 2 + $c->[1] ** 2 + $c->[2] ** 2);
            if ($l > 0) { push @d, [map { $_ / $l } @$c]; next }
        }
        die { reason => "cosmetic side '" . (ref $c ? JSON::PP->new->canonical->encode($c) : $c) . "' is not a side name or a non-zero [x, y, z]", options => [sort keys %SIDES] };
    }
    return \@d;
}

sub cosmetic_down ($cand, $dirs) {
    my $lim = cos($COSMETIC_DEG * atan2(1, 1) / 45);
    for my $d (@$dirs) {
        my $dot = $d->[0] * $cand->{down}[0] + $d->[1] * $cand->{down}[1] + $d->[2] * $cand->{down}[2];
        return 1 if $dot > $lim;
    }
    return 0;
}

# how each cosmetic side leans in a candidate: degrees from straight up (0 = faces up, 90 = a vertical wall)
sub cosmetic_tilts ($cand, $list) {
    my $dirs = cosmetic_dirs($list);
    my %t;
    for my $k (0 .. $#$dirs) {
        my $d = $dirs->[$k];
        my $up = -($d->[0] * $cand->{down}[0] + $d->[1] * $cand->{down}[1] + $d->[2] * $cand->{down}[2]);
        $up = 1 if $up > 1; $up = -1 if $up < -1;
        my $name = ref $list->[$k] ? JSON::PP->new->canonical->encode($list->[$k]) : $list->[$k];
        $t{$name} = 0 + sprintf('%.0f', atan2(sqrt(1 - $up * $up), $up) * 45 / atan2(1, 1));
    }
    return \%t;
}

# layer lines on a cosmetic side: none facing straight up or as a vertical wall, steps in between (worst near
# 45 deg), and rougher still when it leans down; each side adds up to $COSMETIC_W to the score when ranking
our $COSMETIC_W = 25;
sub cosmetic_cost ($cand, $dirs) {
    my $cost = 0;
    for my $d (@$dirs) {
        my $up = -($d->[0] * $cand->{down}[0] + $d->[1] * $cand->{down}[1] + $d->[2] * $cand->{down}[2]);
        $up = 1 if $up > 1; $up = -1 if $up < -1;
        my $a = atan2(sqrt(1 - $up * $up), $up);                  # radians from up
        $cost += $up >= 0 ? sin(2 * $a) : 1 - $up;               # sin(2a): 0 at up and at a wall, 1 at 45 deg
    }
    return $cost * $COSMETIC_W;
}

sub pick ($an, $want, %o) {
    my $cos = cosmetic_dirs($o{cosmetic});
    my @c = grep { !cosmetic_down($_, $cos) } @{ $an->{candidates} };
    # with cosmetic sides, rank by score plus how much layer steps show on them (a stable sort keeps ties in order)
    if (@$cos) {
        my $i = 0;
        @c = map { $_->[2] } sort { $a->[0] <=> $b->[0] || $a->[1] <=> $b->[1] }
             map { [0 + sprintf('%.3f', $_->{score} + cosmetic_cost($_, $cos)), $i++, $_] } @c;
    }
    # auto skips candidates already tried that supports could not fix (Job::plan)
    @c = grep { !$o{skip}{ $_->{id} } } @c if $o{skip} && $want eq 'auto';
    die { reason => "every candidate orientation of '$an->{stl}' turns a cosmetic side down", options => [sort keys %SIDES] } unless @c;
    my @opts = map { my $x = $_; "$x->{id}: $x->{label} (score $x->{score}" . ($x->{printable_now} ? ')' : '; needs ' . join(' and ', ($x->{flags}{needs_supports} || $x->{flags}{weak_base} ? 'supports' : ()), ($x->{flags}{needs_drains} ? 'drain holes' : ())) . ')') } @c[0 .. ($#c < 5 ? $#c : 5)];
    if ($want eq 'auto') {
        my ($b) = grep { $_->{printable_now} } @c;
        return $b if $b;
        # with supports (M4): the best one that needs no drain holes, else the best one (a raft may vent it)
        if ($o{supports}) {
            ($b) = grep { !$_->{flags}{needs_drains} } @c;
            return $b // $c[0];
        }
        die { reason => "no orientation of '$an->{stl}'" . (@$cos ? ' that keeps the cosmetic sides up' : '') . " prints without supports or drain holes; plan with supports 'auto' adds supports, or pick one explicitly",
              options => \@opts };
    }
    my ($b) = grep { $_->{id} eq $want } @c;
    return $b if $b;
    die { reason => "orientation '$want' is not a candidate of '$an->{stl}'" . (@$cos ? ' (or it turns a cosmetic side down)' : ''), options => \@opts };
}

# write PNG renders of candidates: returns { id => path }
sub renders ($stl, $cands, $dir, $size = 320) {
    require Compress::Zlib;
    my %out;
    for my $c (@$cands) {
        my $m = STLSlicer::Plate::rotation_matrix($c->{rotate});
        my $rgb = STLSlicer::render_rgb($stl, $m, $size, $size);
        my $path = "$dir/orient_$c->{id}.png";
        write_png($path, $size, $size, $rgb);
        $out{ $c->{id} } = $path;
    }
    return \%out;
}

sub write_png ($path, $w, $h, $rgb) {
    require Compress::Zlib;
    my $raw = join '', map { "\0" . substr($rgb, $_ * $w * 3, $w * 3) } 0 .. $h - 1;
    my $chunk = sub ($type, $data) { pack('N', length $data) . $type . $data . pack('N', Compress::Zlib::crc32($type . $data)) };
    my $png = "\x89PNG\r\n\x1a\n" . $chunk->('IHDR', pack('NNCCCCC', $w, $h, 8, 2, 0, 0, 0))
            . $chunk->('IDAT', Compress::Zlib::compress($raw, 9)) . $chunk->('IEND', '');
    open my $fh, '>:raw', "$path.tmp" or die "cannot write $path: $!\n";
    print $fh $png; close $fh or die "cannot write $path: $!\n";
    rename "$path.tmp", $path or die "cannot rename $path: $!\n";
}

1;
