package STLSlicer::Plate;
# Multi-part plates (PLAN.md §5.9, M1b): read a list of parts, expand copies,
# lay them out on the plate and check that they do not collide. All decisions
# here are deterministic: the same parts in the same order give the same plate.
#
# With a footprint callback, collisions are checked on each part's real xy
# footprint (its projection rasterized on a 0.5 mm grid, conservatively, and
# the placed ones grown by the gap), so shapes that nest (an L beside an L, a
# small part inside a ring's bounding box) pack closer. Without one, the
# bounding boxes plus the gap are compared. Supported parts carry their raft
# in their footprint.
use v5.36;
use JSON::PP ();
use STLSlicer::Text ();
use File::Basename qw(dirname);
use File::Spec;
use POSIX qw(floor);

our $DEFAULT_GAP_MM = 3;
sub default_gap_mm () { $DEFAULT_GAP_MM }
my %PART_KEYS = map { $_ => 1 } qw(stl copies rotate orient cosmetic at z name);
my %SCENE_KEYS = map { $_ => 1 } qw(parts gap_mm);

sub _refuse ($reason, $options = undef) { die { reason => $reason, (defined $options ? (options => $options) : ()) } }

our $CELL_MM = 0.5;

# footprint helpers: a mask is { w, h, rows => [ [x0, bytes], ... ] } (one
# entry per row, undef for an empty row; bytes "\1" = covered, from x0)
sub _mask ($fp) {
    my ($w, $h) = @$fp{qw(w h)};
    my @rows;
    for my $y (0 .. $h - 1) {
        my $r = substr($fp->{mask}, $y * $w, $w);
        my $a = index($r, "\1");
        if ($a < 0) { push @rows, undef; next }
        my $b = rindex($r, "\1");
        push @rows, [$a, substr($r, $a, $b - $a + 1)];
    }
    return { w => $w, h => $h, rows => \@rows };
}

# grow a mask by a disc of radius $R cells; the result is offset by -ceil(R)
sub _grow ($m, $R) {
    my $r = int($R); $r++ if $r < $R;
    my ($w, $h) = ($m->{w} + 2 * $r, $m->{h} + 2 * $r);
    my @out = map { "\0" x $w } 1 .. $h;
    my %hw = map { my $dy = $_; my $q = $R * $R - $dy * $dy; ($dy => ($q < 0 ? -1 : int(sqrt($q) + 1e-9))) } -$r .. $r;
    for my $y (0 .. $m->{h} - 1) {
        my $row = $m->{rows}[$y] or next;
        my ($x0, $bytes) = @$row;
        my %wide;   # this row widened by k on each side
        for my $dy (-$r .. $r) {
            my $k = $hw{$dy}; next if $k < 0;
            my $wb = $wide{$k} //= do {
                my $o = "\0" x (length($bytes) + 2 * $k);
                substr($o, $_, length $bytes) |.= $bytes for 0 .. 2 * $k;
                $o;
            };
            substr($out[$y + $r + $dy], $x0 + $r - $k, length $wb) |.= $wb;
        }
    }
    my @rows = map { my $a = index($_, "\1"); $a < 0 ? undef : [$a, substr($_, $a, rindex($_, "\1") - $a + 1)] } @out;
    return { w => $w, h => $h, rows => \@rows, off => $r };
}

# does mask $m at cell (ox, oy) touch anything in the plate grid?
sub _hits ($g, $m, $ox, $oy) {
    my ($GW, $GH) = @$g{qw(w h)};
    for my $y (0 .. $m->{h} - 1) {
        my $row = $m->{rows}[$y] or next;
        my $gy = $oy + $y; next if $gy < 0 || $gy >= $GH;
        my ($x0, $bytes) = @$row;
        my ($a, $len) = ($ox + $x0, length $bytes);
        if ($a < 0) { $bytes = substr($bytes, -$a); $len += $a; $a = 0 }
        $len = $GW - $a if $a + $len > $GW;
        next if $len <= 0;
        return 1 if (substr($g->{rows}[$gy], $a, $len) &. substr($bytes, 0, $len)) =~ tr/\1//;
    }
    return 0;
}

sub _stamp ($g, $m, $ox, $oy) {
    my ($GW, $GH) = @$g{qw(w h)};
    for my $y (0 .. $m->{h} - 1) {
        my $row = $m->{rows}[$y] or next;
        my $gy = $oy + $y; next if $gy < 0 || $gy >= $GH;
        my ($x0, $bytes) = @$row;
        my ($a, $len) = ($ox + $x0, length $bytes);
        if ($a < 0) { $bytes = substr($bytes, -$a); $len += $a; $a = 0 }
        $len = $GW - $a if $a + $len > $GW;
        next if $len <= 0;
        substr($g->{rows}[$gy], $a, $len) |.= substr($bytes, 0, $len);
    }
}

sub _num ($v) { defined $v && !ref $v && $v =~ m/\A-?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?\z/ }

# rotate [rx, ry, rz] in degrees, applied about X, then Y, then Z
# (R = Rz * Ry * Rx). Multiples of 90 degrees are exact.
sub rotation_matrix ($deg) {
    my @cs = map {
        my $d = $_ - 360 * floor($_ / 360);
        my %exact = (0 => [1, 0], 90 => [0, 1], 180 => [-1, 0], 270 => [0, -1]);
        $exact{$d} // do { my $r = $d * atan2(1, 1) / 45; [cos($r), sin($r)] };
    } @$deg;
    my (($cx, $sx), ($cy, $sy), ($cz, $sz)) = map { @$_ } @cs;
    my @rx = (1, 0, 0, 0, $cx, -$sx, 0, $sx, $cx);
    my @ry = ($cy, 0, $sy, 0, 1, 0, -$sy, 0, $cy);
    my @rz = ($cz, -$sz, 0, $sz, $cz, 0, 0, 0, 1);
    my $mul = sub ($a, $b) {
        [map { my ($i, $j) = (int($_ / 3), $_ % 3); $a->[$i*3] * $b->[$j] + $a->[$i*3+1] * $b->[3+$j] + $a->[$i*3+2] * $b->[6+$j] } 0 .. 8];
    };
    return [map { $_ + 0 } @{ $mul->(\@rz, $mul->(\@ry, \@rx)) }];
}

# read a scene file: { "gap_mm": 3, "parts": [ { "stl": "a.stl", "copies": 2,
# "rotate": [0,0,90], "at": [x,y], "z": 0, "name": "lid" } ] }
# Relative stl paths are relative to the scene file.
sub read_scene ($path) {
    open my $fh, '<:raw', $path or _refuse("scene file '$path' cannot be read: $!");
    my $txt = do { local $/; <$fh> };
    my $s = eval { STLSlicer::Text::bytes(JSON::PP->new->utf8->relaxed->decode($txt)) };
    _refuse("scene file '$path' is not valid JSON: " . ($@ =~ s/ at \S+ line \d+.*//sr)) unless $s;
    _refuse("scene must be a JSON object with a 'parts' list") unless ref $s eq 'HASH' && ref $s->{parts} eq 'ARRAY';
    my @bad = grep { !$SCENE_KEYS{$_} } sort keys %$s;
    _refuse("unknown scene key '$bad[0]'", [sort keys %SCENE_KEYS]) if @bad;
    my $dir = dirname($path);
    for my $p (@{ $s->{parts} }) {
        _refuse("every scene part must be an object with 'stl'") unless ref $p eq 'HASH' && defined $p->{stl};
        $p->{stl} = File::Spec->catfile($dir, $p->{stl}) unless File::Spec->file_name_is_absolute($p->{stl});
    }
    return $s;
}

# plan(\%params, \@parts, gap_mm => N, info => \&mesh_info)
#   params: engine params (size_x, size_y, size_z)
#   parts:  [ { stl, copies, rotate, at, z, name } ]
#   info:   sub ($stl, $rotation) -> { min, max, volume_mm3, triangles }
#   footprint: sub ($stl, $rotation) -> { w, h, cell_mm, min, mask } (optional;
#           STLSlicer::mesh_footprint): compare real footprints, not boxes
#   orient: sub ($stl, 'auto'|'cN', $cosmetic) -> chosen candidate { id, rotate, ... } (dies to refuse)
# Returns [ { part => index, copy => k, stl, name, rotate, rotation, size,
#             place => { at_x, at_y, z_mm, rotation }, volume_mm3, fixed } ]
# in the order the parts were given. Dies with { reason, options } on refusal.
sub plan ($params, $parts, %o) {
    my $gap = $o{gap_mm} // $DEFAULT_GAP_MM;
    _refuse("gap must be between 0 and 50 mm") unless _num($gap) && $gap >= 0 && $gap <= 50;
    my $info = $o{info} or die "plan: info callback missing\n";
    my ($PX, $PY, $PZ) = @$params{qw(size_x size_y size_z)};
    _refuse("no parts given") unless @$parts;

    my (@inst, %cache);
    for my $i (0 .. $#$parts) {
        my $p = $parts->[$i];
        my @bad = grep { !$PART_KEYS{$_} } sort keys %$p;
        _refuse("part $i: unknown key '$bad[0]'", [sort keys %PART_KEYS]) if @bad;
        my $stl = $p->{stl};
        _refuse("part $i: stl file '$stl' does not exist or is not readable") unless defined $stl && -f $stl && -r _;
        my $copies = $p->{copies} // 1;
        _refuse("part $i: copies must be a whole number from 1 to 100") unless $copies =~ m/\A[0-9]+\z/ && $copies >= 1 && $copies <= 100;
        my ($rot, $orient);
        _refuse("part $i: 'cosmetic' only works with 'orient'") if defined $p->{cosmetic} && !defined $p->{orient};
        if (defined $p->{orient}) {
            _refuse("part $i: give 'rotate' or 'orient', not both") if defined $p->{rotate};
            _refuse("part $i: orient must be 'auto' or a candidate id such as 'c3'") unless !ref $p->{orient} && $p->{orient} =~ m/\A(?:auto|c\d+)\z/;
            my $cb = $o{orient} or _refuse("part $i: orientation analysis is not available here");
            $orient = $cb->($stl, $p->{orient}, $p->{cosmetic});
            $rot = $orient->{rotate};
        }
        $rot //= $p->{rotate} // [0, 0, 0];
        _refuse("part $i: rotate must be [x, y, z] in degrees") unless ref $rot eq 'ARRAY' && @$rot == 3 && !grep { !_num($_) } @$rot;
        my $at = $p->{at};
        if (defined $at) {
            _refuse("part $i: at must be [x, y] in mm") unless ref $at eq 'ARRAY' && @$at == 2 && !grep { !_num($_) } @$at;
            _refuse("part $i: 'at' fixes one position, so copies must be 1 (give each copy as its own part)") if $copies > 1;
        }
        my $z = $p->{z} // 0;
        _refuse("part $i: z must be between 0 and 50 mm") unless _num($z) && $z >= 0 && $z <= 50;
        my $is_rot = grep { $_ != 0 } @$rot;
        my $matrix = $is_rot ? rotation_matrix($rot) : undef;
        my $key = join ',', $stl, @$rot;
        my $mi = $cache{$key} //= $info->($stl, $matrix);
        my $fp = $o{footprint} ? ($cache{"fp:$key"} //= _mask($o{footprint}->($stl, $matrix, $CELL_MM))) : undef;
        my @size = map { $mi->{max}[$_] - $mi->{min}[$_] } 0 .. 2;
        if ($size[0] > $PX || $size[1] > $PY || $size[2] + $z > $PZ) {
            _refuse(sprintf("part $i ('%s') is %.1f x %.1f x %.1f mm%s; the platform is %.2f x %.2f x %.0f mm (parts are not rotated or scaled automatically)",
                $p->{name} // $stl, @size, ($z ? sprintf(" on a %.1f mm lift", $z) : ''), $PX, $PY, $PZ));
        }
        for my $k (1 .. $copies) {
            push @inst, { part => $i, copy => $k, stl => $stl, name => $p->{name}, rotate => [map { $_ + 0 } @$rot],
                          rotation => $matrix, size => \@size, (defined $fp ? (fp => $fp, fp_key => $key) : ()), z_mm => $z + 0, volume_mm3 => $mi->{volume_mm3},
                          triangles => $mi->{triangles}, (defined $orient ? (orient => $orient) : ()),
                          (defined $at ? (at => [map { $_ + 0 } @$at], fixed => 1) : ()) };
        }
    }

    my $box = sub ($in, $x, $y) { [$x - $in->{size}[0] / 2, $y - $in->{size}[1] / 2, $x + $in->{size}[0] / 2, $y + $in->{size}[1] / 2] };
    my $inside = sub ($b) { $b->[0] >= -1e-9 && $b->[1] >= -1e-9 && $b->[2] <= $PX + 1e-9 && $b->[3] <= $PY + 1e-9 };
    my $clear = sub ($a, $b) { $a->[2] + $gap <= $b->[0] + 1e-9 || $b->[2] + $gap <= $a->[0] + 1e-9
                            || $a->[3] + $gap <= $b->[1] + 1e-9 || $b->[3] + $gap <= $a->[1] + 1e-9 };
    # footprints: the plate grid holds the placed parts grown by the gap (plus
    # the cells a conservative raster can be off by: sqrt 2, and one more for a
    # part off the grid, whose position is rounded to it)
    my $use_fp = $o{footprint} ? 1 : 0;
    my ($grid, %grown);
    if ($use_fp) {
        my ($GW, $GH) = (int($PX / $CELL_MM) + 1, int($PY / $CELL_MM) + 1);
        $grid = { w => $GW, h => $GH, rows => [map { "\0" x $GW } 1 .. $GH] };
    }
    my $cell_of = sub ($in, $x, $y) { (floor(($x - $in->{size}[0] / 2) / $CELL_MM + 0.5), floor(($y - $in->{size}[1] / 2) / $CELL_MM + 0.5)) };
    my $put = sub ($in, $x, $y, $off_grid) {
        return unless $use_fp;
        my $gm = $grown{"$in->{fp_key}:$off_grid"} //= _grow($in->{fp}, $gap / $CELL_MM + sqrt(2) + ($off_grid ? 1 : 0));
        my ($ox, $oy) = $cell_of->($in, $x, $y);
        _stamp($grid, $gm, $ox - $gm->{off}, $oy - $gm->{off});
    };
    my $free = sub ($in, $x, $y) {
        my ($ox, $oy) = $cell_of->($in, $x, $y);
        return !_hits($grid, $in->{fp}, $ox, $oy);
    };
    my $label = sub ($in) { sprintf("part %d%s", $in->{part}, ($in->{copy} > 1 || grep({ $_->{part} == $in->{part} && $_->{copy} > 1 } @inst)) ? " copy $in->{copy}" : '') };

    # fixed parts first: inside the plate and clear of each other
    my @placed;
    for my $in (grep { $_->{fixed} } @inst) {
        my $b = $box->($in, @{ $in->{at} });
        _refuse(sprintf("%s at (%.2f, %.2f) reaches outside the platform (x %.2f..%.2f, y %.2f..%.2f; the platform is 0..%.2f x 0..%.2f mm)",
            $label->($in), @{ $in->{at} }, $b->[0], $b->[2], $b->[1], $b->[3], $PX, $PY)) unless $inside->($b);
        for my $o (@placed) {
            next if $clear->($b, $o->{box});
            next if $use_fp && do { my $g1 = { w => $grid->{w}, h => $grid->{h}, rows => [map { "\0" x $grid->{w} } 1 .. $grid->{h}] };
                                    my $gm = $grown{"$o->{fp_key}:1"} //= _grow($o->{fp}, $gap / $CELL_MM + sqrt(2) + 1);
                                    my ($ox, $oy) = $cell_of->($o, @{ $o->{at} });
                                    _stamp($g1, $gm, $ox - $gm->{off}, $oy - $gm->{off});
                                    my ($nx, $ny) = $cell_of->($in, @{ $in->{at} });
                                    !_hits($g1, $in->{fp}, $nx, $ny) };
            _refuse(sprintf("%s at (%.2f, %.2f) is closer than the %.1f mm gap to %s (%s are compared); move one, or leave 'at' out to place it automatically",
                $label->($in), @{ $in->{at} }, $gap, $label->($o), $use_fp ? 'footprints' : 'bounding boxes'));
        }
        $in->{box} = $b; push @placed, $in;
        $put->($in, @{ $in->{at} }, 1);
    }

    # automatic parts, biggest footprint first (stable by list order): the
    # free spot nearest the plate centre, 1 mm steps. If that leaves a part
    # without room, lay them out again in rows from the plate's corner, which
    # packs closer (nested footprints in particular); the group is centred
    # afterwards either way.
    my @auto = sort { $b->{size}[0] * $b->{size}[1] <=> $a->{size}[0] * $a->{size}[1] || $a->{part} <=> $b->{part} || $a->{copy} <=> $b->{copy} }
               grep { !$_->{fixed} } @inst;
    if (@auto) {
        my ($cx, $cy) = ($PX / 2, $PY / 2);
        my ($nx, $ny) = (floor($cx), floor($cy));
        # nearest first; on a tie prefer staying in the row (the plate is wide)
        my @near = map { [$cx + $_->[0], $cy + $_->[1]] }
                   sort { $a->[2] <=> $b->[2] || abs($a->[1]) <=> abs($b->[1]) || $a->[0] <=> $b->[0] || $a->[1] <=> $b->[1] }
                   map { my $dx = $_; map { [$dx, $_, $dx * $dx + $_ * $_] } -$ny .. $ny } -$nx .. $nx;
        my $rows = sub ($in) {
            my ($sx, $sy) = @{ $in->{size} }[0, 1];
            map { my $y = $_ + $sy / 2; map { [$_ + $sx / 2, $y] } 0 .. floor($PX - $sx + 1e-9) } 0 .. floor($PY - $sy + 1e-9);
        };
        my @fixed = @placed;
        my $grid0 = $use_fp ? [@{ $grid->{rows} }] : undef;
        my $place = sub ($cands) {
            @placed = @fixed;
            $grid->{rows} = [@$grid0] if $use_fp;
            for my $in (@auto) {
                my ($found, $snapped);
                for my $c (ref $cands eq 'CODE' ? $cands->($in) : @$cands) {
                    my ($x, $y) = @$c;
                    my $b = $box->($in, $x, $y);
                    next unless $inside->($b);
                    if (grep { !$clear->($b, $_->{box}) } @placed) {
                        next unless $use_fp;
                        # boxes too close: compare footprints, with the part
                        # moved onto the grid so its mask lands where it is tested
                        my ($ox, $oy) = $cell_of->($in, $x, $y);
                        ($x, $y) = ($ox * $CELL_MM + $in->{size}[0] / 2, $oy * $CELL_MM + $in->{size}[1] / 2);
                        $b = $box->($in, $x, $y);
                        next unless $inside->($b) && $free->($in, $x, $y);
                        $snapped = 1;
                    }
                    $found = $b; last;
                }
                return $in unless $found;
                $in->{box} = $found; $in->{at} = [($found->[0] + $found->[2]) / 2, ($found->[1] + $found->[3]) / 2];
                push @placed, $in;
                $put->($in, @{ $in->{at} }, $snapped ? 0 : 1);
            }
            return undef;
        };
        my $fail = $place->(\@near);
        if ($fail) {
            my $n1 = @placed;
            my $fail2 = $place->($rows);
            if ($fail2) {
                my ($in, $n) = $n1 >= @placed ? ($fail, $n1) : ($fail2, scalar @placed);
                _refuse(sprintf("the parts do not fit on the platform with a %.1f mm gap: %d of %d placed, %s (%.1f x %.1f mm) has no room",
                    $gap, $n, scalar(@inst), $label->($in), @{ $in->{size} }[0, 1]),
                    ["fewer copies", "a smaller gap (--gap)", "rotate parts about z"]);
            }
        }
        # with no fixed parts, centre the whole group on the plate
        unless (grep { $_->{fixed} } @inst) {
            my @u = (1e300, 1e300, -1e300, -1e300);
            for my $in (@auto) {
                $u[0] = $in->{box}[0] if $in->{box}[0] < $u[0]; $u[1] = $in->{box}[1] if $in->{box}[1] < $u[1];
                $u[2] = $in->{box}[2] if $in->{box}[2] > $u[2]; $u[3] = $in->{box}[3] if $in->{box}[3] > $u[3];
            }
            my ($sx, $sy) = ($cx - ($u[0] + $u[2]) / 2, $cy - ($u[1] + $u[3]) / 2);
            for my $in (@auto) {
                $in->{at} = [$in->{at}[0] + $sx, $in->{at}[1] + $sy];
                $in->{box} = $box->($in, @{ $in->{at} });
            }
        }
    }
    for my $in (@inst) {
        delete @$in{qw(fp fp_key box)};
        $in->{place} = { at_x => $in->{at}[0], at_y => $in->{at}[1], z_mm => $in->{z_mm},
                         (defined $in->{rotation} ? (rotation => $in->{rotation}) : ()) };
    }
    return \@inst;
}

1;
