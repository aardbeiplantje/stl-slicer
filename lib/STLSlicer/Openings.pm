package STLSlicer::Openings;
# Designed holes the resin may close: openings through the part (along x, y or
# z as printed) narrower than the smallest hole that stayed open on the resin's
# calibration plate (support_model.hole_min_d_mm), or 0.8 mm when the resin is
# not calibrated. The holes are kept as designed (AGENTS.md rule 5); the plan
# only says which ones may close.
use v5.36;
use STLSlicer;

our $DEFAULT_MIN_D_MM = 0.8;
our $STEP_MM = 0.3;
our $MIN_D_MM = 0.2;     # narrower loops are tessellation slivers, not holes the printer could make
our $MIN_PLANES = 3;     # a hole runs some length (0.9 mm); one or two sections are slivers where surfaces nearly touch
my @AXIS = qw(x y z);

sub limit ($params) {
    my $c = $params->{hole_min_d_mm};
    return defined $c ? ($c + 0, 1) : ($DEFAULT_MIN_D_MM, 0);
}

# find($stl, $matrix|undef, $limit_mm) -> [ { axis, dir, tilt_deg, at => [x,y,z], d_mm, length_mm } ], narrowest first
# The part is cut across x, y and z. A hole at an angle shows in each plane as an ellipse that moves from
# plane to plane: its sections are followed along the line they make, the line is the hole's direction
# (`dir`, unit; `axis` is the nearest of x, y, z and `tilt_deg` how far it is from it), and the size and
# length are those of the hole across its own axis (a section at tilt t has 1/cos t the area). A hole seen
# from two axes is kept once, from the axis it is closest to.
our $MAX_TILT_DEG = 55;    # every direction is within 54.7 deg of x, y or z
our $FIT_PLANES = 5;       # sections needed to tell a hole's direction (1.5 mm)
sub find ($stl, $matrix, $limit) {
    my $ct = cos($MAX_TILT_DEG * 3.14159265358979 / 180);
    my $hits = STLSlicer::_openings($stl, $matrix, $STEP_MM, $limit / sqrt($ct));
    my $slope_max = sqrt(1 - $ct * $ct) / $ct;
    my @g;
    for my $h (grep { $_->{d_mm} >= $MIN_D_MM / 2 } @$hits) {
        my $ax = $h->{axis};
        my $iw = $ax;                                      # the coordinate along the scan
        my @uv = grep { $_ != $iw } 0 .. 2;
        my $w = $h->{at}[$iw];
        my ($best, $bd);
        for my $c (@g) {
            next unless $c->{axis} == $ax;
            my $dw = $w - $c->{last_w};
            next unless $dw > 1e-9 && $dw <= 1.5 * $STEP_MM + 1e-9;    # the next plane (or one skipped), one section per plane
            my $r = ($h->{d_mm} > $c->{d_mm} ? $h->{d_mm} : $c->{d_mm}) / 2 + 0.1;
            my @p = @{ $c->{last} }[@uv];
            if ($c->{n} > 1) {                             # where the line so far says the next section is
                my $span = $c->{last_w} - $c->{first_w};
                $p[$_] += ($c->{last}[$uv[$_]] - $c->{first}[$uv[$_]]) / $span * $dw for 0, 1;
            } else {
                $r += $slope_max * $dw;
            }
            my $d = sqrt(($h->{at}[$uv[0]] - $p[0]) ** 2 + ($h->{at}[$uv[1]] - $p[1]) ** 2);
            next if $d > $r;
            ($best, $bd) = ($c, $d) if !defined $bd || $d < $bd;
        }
        if ($best) {
            $best->{last} = $h->{at}; $best->{last_w} = $w; $best->{n}++;
            $best->{d_mm} = $h->{d_mm} if $h->{d_mm} < $best->{d_mm};
            $best->{d_max} = $h->{d_mm} if $h->{d_mm} > $best->{d_max};
            push @{ $best->{pts} }, $h->{at};
        } else {
            push @g, { axis => $ax, first => $h->{at}, last => $h->{at}, first_w => $w, last_w => $w, d_mm => $h->{d_mm}, d_max => $h->{d_mm}, n => 1, pts => [$h->{at}] };
        }
    }
    my @o;
    for my $c (grep { $_->{n} >= $MIN_PLANES } @g) {
        my $iw = $c->{axis};
        my @uv = grep { $_ != $iw } 0 .. 2;
        my @mean = (0, 0, 0);
        for my $p (@{ $c->{pts} }) { $mean[$_] += $p->[$_] for 0 .. 2 }
        $_ /= $c->{n} for @mean;
        my ($sww, @swu) = (0, 0, 0);                       # least squares: u and v against w
        for my $p (@{ $c->{pts} }) {
            my $dw = $p->[$iw] - $mean[$iw];
            $sww += $dw * $dw;
            $swu[$_] += $dw * ($p->[$uv[$_]] - $mean[$uv[$_]]) for 0, 1;
        }
        my @k = map { $sww > 0 ? $swu[$_] / $sww : 0 } 0, 1;
        my ($res, $tol) = (0, $c->{d_mm} / 4 > 0.05 ? $c->{d_mm} / 4 : 0.05);
        for my $p (@{ $c->{pts} }) {                       # how far the sections lie from that line
            my $dw = $p->[$iw] - $mean[$iw];
            for my $i (0, 1) { my $e = abs($p->[$uv[$i]] - $mean[$uv[$i]] - $k[$i] * $dw); $res = $e if $e > $res }
        }
        if ($c->{n} < $FIT_PLANES) {                       # too short to tell a direction: along the axis, as tight as a straight hole
            my $spread = 0;
            for my $p (@{ $c->{pts} }) {
                my $e = sqrt(($p->[$uv[0]] - $mean[$uv[0]]) ** 2 + ($p->[$uv[1]] - $mean[$uv[1]]) ** 2);
                $spread = $e if $e > $spread;
            }
            next if $spread > $c->{d_mm} / 2 + 0.1;
            @k = (0, 0);
        } else {
            next if $res > $tol;                           # not a straight hole: sections of something else
        }
        my @dir = (0, 0, 0);
        $dir[$iw] = 1;
        $dir[$uv[$_]] = $k[$_] for 0, 1;
        my $len = sqrt($dir[0] ** 2 + $dir[1] ** 2 + $dir[2] ** 2);
        $_ /= $len for @dir;
        my $cos = 1 / $len;
        next if $cos < $ct - 1e-9;
        my $d = $c->{d_mm} * sqrt($cos);
        next if $d < $MIN_D_MM || $c->{d_max} * sqrt($cos) >= $limit;    # every section of it under the limit
        push @o, { axis => $iw, dir => \@dir, cos => $cos, d => $d, at => \@mean, len => $c->{n} * $STEP_MM / $cos + $d * sqrt(abs(1 - $cos * $cos)) / $cos };   # at each mouth a plane closes round it only r tan t in
    }
    # the same hole from two axes: keep the view closest to the hole's own axis
    @o = sort { $b->{cos} <=> $a->{cos} || $a->{axis} <=> $b->{axis} } @o;
    my @keep;
    for my $h (@o) {
        my $dup = 0;
        for my $k (@keep) {
            next if $k->{axis} == $h->{axis};
            my $dot = abs($h->{dir}[0] * $k->{dir}[0] + $h->{dir}[1] * $k->{dir}[1] + $h->{dir}[2] * $k->{dir}[2]);
            next if $dot < cos(15 * 3.14159265358979 / 180);
            my @r = map { $h->{at}[$_] - $k->{at}[$_] } 0 .. 2;          # the centre's distance from the kept hole's line
            my $along = $r[0] * $k->{dir}[0] + $r[1] * $k->{dir}[1] + $r[2] * $k->{dir}[2];
            my $off = sqrt(abs(($r[0] ** 2 + $r[1] ** 2 + $r[2] ** 2) - $along * $along));
            next if $off > ($h->{d} > $k->{d} ? $h->{d} : $k->{d}) / 2 + 0.3;
            $dup = 1; last;
        }
        push @keep, $h unless $dup;
    }
    @o = map { {
        axis => $AXIS[$_->{axis}], d_mm => 0 + sprintf('%.2f', $_->{d}),
        dir => [map { 0 + sprintf('%.3f', $_) } @{ $_->{dir} }],
        tilt_deg => 0 + sprintf('%.1f', 180 / 3.14159265358979 * atan2(sqrt(abs(1 - $_->{cos} ** 2)), $_->{cos})),
        at => [map { 0 + sprintf('%.2f', $_) } @{ $_->{at} }],
        length_mm => 0 + sprintf('%.1f', $_->{len}),
    } } @keep;
    return [sort { $a->{d_mm} <=> $b->{d_mm} || $a->{axis} cmp $b->{axis} || $a->{at}[0] <=> $b->{at}[0] || $a->{at}[1] <=> $b->{at}[1] || $a->{at}[2] <=> $b->{at}[2] } @o];
}

# "along z", or "along z, tilted 30 deg toward +x"
sub direction_words ($h) {
    return "along $h->{axis}" if !$h->{dir} || ($h->{tilt_deg} // 0) < 5;
    my $iw = { x => 0, y => 1, z => 2 }->{ $h->{axis} };
    my ($m) = sort { abs($h->{dir}[$b]) <=> abs($h->{dir}[$a]) || $a <=> $b } grep { $_ != $iw } 0 .. 2;
    return sprintf('along %s, tilted %.0f deg toward %s%s', $h->{axis}, $h->{tilt_deg}, $h->{dir}[$m] < 0 ? '-' : '+', $AXIS[$m]);
}

# the risk line for a part, or ()
sub risk ($label, $open, $limit, $calibrated) {
    return () unless @$open;
    my @s = map { sprintf('%.2f mm %s at (%.1f, %.1f, %.1f)', $_->{d_mm}, direction_words($_), @{ $_->{at} }) } @$open[0 .. ($#$open < 2 ? $#$open : 2)];
    return sprintf('%s: %d opening(s) narrower than %.1f mm (%s) may close up with this resin: %s%s; they are kept as designed',
                   $label, scalar @$open, $limit, $calibrated ? "the smallest hole that stayed open on the calibration plate" : 'not calibrated, a common limit',
                   join('; ', @s), @$open > 3 ? '; ...' : '');
}

1;
