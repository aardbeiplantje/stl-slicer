package STLSlicer::Walls;
# Thin walls (M11 open item; a risk for every part): solid thinner than the resin's smallest wall
# (support_model.wall_min_mm from the resin profile, else $DEFAULT_MIN_MM, a common limit for resin parts). The
# engine (ss_thin_walls) finds pieces per layer, across the layers (a 2-D opening) and along z (short runs); here
# they are joined across layers into regions. A region across the layers counts when it is at least the limit
# high (the last layer of a dome or a cone's tip is not a wall) and its section the limit square (an acute vertical
# corner leaves a sliver a cell wide); one along z when it is at least the limit square.
# Nothing is changed: the plan names the regions (a downloaded model keeps its geometry, AGENTS.md rule 5).
use v5.36;
use STLSlicer;

our $DEFAULT_MIN_MM = 0.6;

sub limit ($params) {
    my $w = $params->{wall_min_mm};
    return defined $w ? ($w + 0, 1) : ($DEFAULT_MIN_MM, 0);
}

# find($stl, $matrix|undef, $min_mm) -> { cell_mm, regions => [ { kind => xy|z, t_mm, box => [x0,y0,z0,x1,y1,z1], mm3|mm2 } ] }, thinnest first
sub find ($stl, $matrix, $min) {
    my $r = STLSlicer::_thin_walls($stl, $matrix, $min, 0);
    my $c = $r->{cell_mm};
    my (@reg, %last);     # %last: kind => layer => [region index of each spot in that layer]
    my @parent;
    my $root = sub ($i) { $i = $parent[$i] while $parent[$i] != $i; $i };
    for my $s (@{ $r->{spots} }) {
        my ($k, $l, $bx) = ($s->{kind}, $s->{layer}, $s->{box});
        my %hit;
        for my $i (@{ $last{$k}{ $l - 1 } // [] }) {
            my $g = $reg[$i];
            next if $bx->[0] > $g->{lb}[2] + $c || $bx->[2] < $g->{lb}[0] - $c || $bx->[1] > $g->{lb}[3] + $c || $bx->[3] < $g->{lb}[1] - $c;
            $hit{ $root->($i) } = 1;
        }
        my @h = sort { $a <=> $b } keys %hit;
        my $i;
        if (@h) {
            $i = shift @h;
            for my $j (@h) {           # merge into the first
                my ($a1, $b1) = ($reg[$i], $reg[$j]);
                $a1->{box}[$_] = $b1->{box}[$_] < $a1->{box}[$_] ? $b1->{box}[$_] : $a1->{box}[$_] for 0 .. 2;
                $a1->{box}[$_] = $b1->{box}[$_] > $a1->{box}[$_] ? $b1->{box}[$_] : $a1->{box}[$_] for 3 .. 5;
                $a1->{cells} += $b1->{cells}; $a1->{t} = $b1->{t} if $b1->{t} < $a1->{t};
                $parent[$j] = $i;
            }
        } else {
            push @reg, { kind => $k, box => [@$bx[0, 1], $s->{z}, @$bx[2, 3], $s->{z}], cells => 0, t => $s->{t_mm} };
            push @parent, $#reg;
            $i = $#reg;
        }
        my $g = $reg[$i];
        $g->{box}[0] = $bx->[0] if $bx->[0] < $g->{box}[0];
        $g->{box}[1] = $bx->[1] if $bx->[1] < $g->{box}[1];
        $g->{box}[3] = $bx->[2] if $bx->[2] > $g->{box}[3];
        $g->{box}[4] = $bx->[3] if $bx->[3] > $g->{box}[4];
        $g->{box}[2] = $s->{z} if $s->{z} < $g->{box}[2];
        $g->{box}[5] = $s->{z} if $s->{z} > $g->{box}[5];
        $g->{cells} += $s->{cells};
        $g->{t} = $s->{t_mm} if $s->{t_mm} < $g->{t};
        $g->{lb} = $bx;          # this layer's box (for the next layer)
        push @{ $last{$k}{$l} }, $i;
    }
    my @out;
    for my $i (0 .. $#reg) {
        next unless $parent[$i] == $i;
        my $g = $reg[$i];
        if ($g->{kind} eq 'xy') {
            my $h = $g->{box}[5] - $g->{box}[2] + $c;
            next if $h < $min - 1e-9;
            # a wall at least as long as the limit (its section, volume / height); thinner pieces are the edges of
            # sharp vertical corners
            next if $g->{cells} * $c ** 3 / $h < $min * $min - 1e-9;
            push @out, { kind => 'xy', t_mm => _r2($g->{t}), height_mm => _r2($h), mm3 => _r2($g->{cells} * $c ** 3), box => [map { _r2($_) } @{ $g->{box} }] };
        } else {
            my $a = $g->{cells} * $c * $c;
            next if $a < $min * $min - 1e-9;
            push @out, { kind => 'z', t_mm => _r2($g->{t}), mm2 => _r2($a), box => [map { _r2($_) } @{ $g->{box} }] };
        }
    }
    @out = sort { $a->{t_mm} <=> $b->{t_mm} || $a->{box}[2] <=> $b->{box}[2] || $a->{box}[0] <=> $b->{box}[0] || $a->{box}[1] <=> $b->{box}[1] } @out;
    return { cell_mm => _r2($c), regions => \@out };
}

sub _r2 ($v) { my $x = 0 + sprintf('%.2f', $v); $x == 0 ? 0 : $x }

# the risk line for a part, or ()
sub risk ($label, $w, $limit, $calibrated) {
    my @r = @{ $w->{regions} // [] };
    return () unless @r;
    my @s = map { $_->{kind} eq 'xy'
                  ? sprintf('%.2f mm thick, %.1f mm high at (%.1f, %.1f, %.1f)', $_->{t_mm}, $_->{height_mm}, _mid($_->{box}))
                  : sprintf('%.2f mm floor or roof, %.0f mm2 at (%.1f, %.1f, %.1f)', $_->{t_mm}, $_->{mm2}, _mid($_->{box})) } @r[0 .. ($#r < 2 ? $#r : 2)];
    return sprintf('%s: %d wall(s) thinner than %.1f mm (%s) may break or not form: %s%s (measured to %.2f mm); they are kept as designed',
                   $label, scalar @r, $limit, $calibrated ? "the resin's smallest wall" : 'a common limit for resin, not calibrated',
                   join('; ', @s), @r > 3 ? '; ...' : '', $w->{cell_mm});
}
sub _mid ($b) { map { ($b->[$_] + $b->[$_ + 3]) / 2 } 0 .. 2 }

1;
