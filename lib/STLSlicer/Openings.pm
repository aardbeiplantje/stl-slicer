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

# find($stl, $matrix|undef, $limit_mm) -> [ { axis, at => [x,y,z], d_mm, length_mm } ], narrowest first
sub find ($stl, $matrix, $limit) {
    my $hits = STLSlicer::_openings($stl, $matrix, $STEP_MM, $limit);
    my @g;
    for my $h (grep { $_->{d_mm} >= $MIN_D_MM / 2 } @$hits) {
        my $ax = $h->{axis};
        my ($iw) = $ax;                                    # the coordinate along the opening
        my @uv = grep { $_ != $iw } 0 .. 2;
        my ($best, $bd);
        for my $c (@g) {
            next unless $c->{axis} == $ax && abs($h->{at}[$iw] - $c->{last_w}) <= 1.5 * $STEP_MM + 1e-9;
            my $d = sqrt(($h->{at}[$uv[0]] - $c->{last}[$uv[0]]) ** 2 + ($h->{at}[$uv[1]] - $c->{last}[$uv[1]]) ** 2);
            next if $d > ($h->{d_mm} > $c->{d_mm} ? $h->{d_mm} : $c->{d_mm}) / 2 + 0.1;
            ($best, $bd) = ($c, $d) if !defined $bd || $d < $bd;
        }
        if ($best) {
            $best->{last} = $h->{at}; $best->{last_w} = $h->{at}[$iw]; $best->{n}++;
            $best->{d_mm} = $h->{d_mm} if $h->{d_mm} < $best->{d_mm};
            $best->{sum}[$_] += $h->{at}[$_] for 0 .. 2;
        } else {
            push @g, { axis => $ax, last => $h->{at}, last_w => $h->{at}[$iw], first_w => $h->{at}[$iw], d_mm => $h->{d_mm}, n => 1, sum => [@{ $h->{at} }] };
        }
    }
    @g = grep { $_->{n} >= $MIN_PLANES && $_->{d_mm} >= $MIN_D_MM } @g;
    my @o = map { my $c = $_; {
        axis => $AXIS[$c->{axis}], d_mm => 0 + sprintf('%.2f', $c->{d_mm}),
        at => [map { 0 + sprintf('%.2f', $c->{sum}[$_] / $c->{n}) } 0 .. 2],
        length_mm => 0 + sprintf('%.1f', $c->{n} * $STEP_MM),
    } } @g;
    return [sort { $a->{d_mm} <=> $b->{d_mm} || $a->{axis} cmp $b->{axis} || $a->{at}[0] <=> $b->{at}[0] || $a->{at}[1] <=> $b->{at}[1] || $a->{at}[2] <=> $b->{at}[2] } @o];
}

# the risk line for a part, or ()
sub risk ($label, $open, $limit, $calibrated) {
    return () unless @$open;
    my @s = map { sprintf('%.2f mm along %s at (%.1f, %.1f, %.1f)', $_->{d_mm}, $_->{axis}, @{ $_->{at} }) } @$open[0 .. ($#$open < 2 ? $#$open : 2)];
    return sprintf('%s: %d opening(s) narrower than %.1f mm (%s) may close up with this resin: %s%s; they are kept as designed',
                   $label, scalar @$open, $limit, $calibrated ? "the smallest hole that stayed open on the calibration plate" : 'not calibrated, a common limit',
                   join('; ', @s), @$open > 3 ? '; ...' : '');
}

1;
