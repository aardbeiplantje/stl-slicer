package STLSlicer::Calibrate;
# M7 v0: the calibration plate (PLAN.md §8.4).
#
# make(): a generated plate for one printer, resin and layer height, printed as
# it is (no supports, no orientation change: the features are meant to fail
# from some size on). On an 80 x 64 x 2 mm base (v2; v1 was 70 x 34, rows A-C):
#   row A  cantilevers: 3 x 3 mm posts with a flat 2 x 1.5 mm arm sticking out
#          by 1 .. 10 mm (its underside hangs free: the cantilever limit)
#   row B  pins of 0.3 .. 1.5 mm diameter, 6 mm tall (the thinnest support tip)
#   row C  vertical holes of 0.5 .. 2.5 mm through a raised pad (hole closure)
#   row D  ramps: posts with a 6 mm arm whose underside rises at 10 .. 45 deg
#          from level (the shallowest overhang that prints without supports)
#   row E  islands: squares of 4 .. 144 mm2, each held only by one 0.4 mm
#          support tip (how much area a tip carries through the peel)
#   row F  walls of 0.2 .. 1.2 mm, 9 mm long and 6.5 mm tall (v3: the smallest
#          wall, support_model.wall_min_mm, which plans warn about)
#   key    a tall 6 x 6 mm block at the right end of row A
# The job dir gets calib.stl, calib.json (every feature, its value and place),
# NAME.goo and report.html with a labelled drawing for the photo.
#
# apply(): what survived, read from the user's photo by the model and given as
# thresholds, becomes the resin's constants: the cantilever limit, the support
# tip diameter, the smallest open hole, the shallowest overhang, the tip area per
# area held, and how the exposure went.
use v5.36;
use JSON::PP ();
use Digest::SHA ();
use POSIX qw(strftime);
use STLSlicer;
use STLSlicer::Plate;
use STLSlicer::Profile ();

our $VERSION_CALIB = 3;     # apply() still takes v1 (rows A-C) and v2 (A-E) plates
our @CANTILEVER_MM = (1, 2, 3, 4, 5, 6, 8, 10);
our @PIN_D_MM      = (0.3, 0.4, 0.5, 0.6, 0.8, 1.0, 1.2, 1.5);
our @HOLE_D_MM     = (0.5, 0.6, 0.8, 1.0, 1.2, 1.5, 2.0, 2.5);
our @SLOPE_DEG     = (10, 15, 20, 25, 30, 35, 40, 45);
our @ISLAND_MM2    = (4, 9, 16, 25, 36, 64, 100, 144);
our @WALL_MM       = (0.2, 0.3, 0.4, 0.5, 0.6, 0.8, 1.0, 1.2);
our $ISLAND_TIP_D  = 0.4;
our $ISLAND_SAFETY = 2;     # tip_area_per_load = this x tip area / the largest island that held
our @PLATE         = qw(ok under over adhesion);
my @SIZE = (80, 64, 12);
my $PITCH = 6;      # feature spacing along x
my $X0 = 4;         # first feature
my $TIP_D_MIN = 0.4;   # Prepare's default tip; calibration only makes it bigger

my $JSON = JSON::PP->new->canonical->pretty;
sub _refuse ($reason, $options = undef) { die { reason => $reason, (defined $options ? (options => $options) : ()) } }

# --- the mesh ---------------------------------------------------------------
sub _box ($x0, $y0, $z0, $x1, $y1, $z1) {
    my @v = ([$x0,$y0,$z0],[$x1,$y0,$z0],[$x1,$y1,$z0],[$x0,$y1,$z0],[$x0,$y0,$z1],[$x1,$y0,$z1],[$x1,$y1,$z1],[$x0,$y1,$z1]);
    my @f = ([0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]);
    return map { [map { $v[$_] } @$_] } @f;
}

# a vertical prism with n sides (outward), the corners on the circle; with $r1 a frustum (radius $r at z0, $r1 at z1)
sub _pin ($cx, $cy, $r, $z0, $z1, $n = 24, $r1 = $r) {
    my @c = map { my $a = 2 * 3.14159265358979 * $_ / $n; [cos($a), sin($a)] } 0 .. $n - 1;
    my @t;
    for my $i (0 .. $n - 1) {
        my ($ua, $ub) = ($c[$i], $c[($i + 1) % $n]);
        my ($a, $b) = ([$cx + $r * $ua->[0], $cy + $r * $ua->[1]], [$cx + $r * $ub->[0], $cy + $r * $ub->[1]]);
        my ($a1, $b1) = ([$cx + $r1 * $ua->[0], $cy + $r1 * $ua->[1]], [$cx + $r1 * $ub->[0], $cy + $r1 * $ub->[1]]);
        push @t, [[$cx, $cy, $z0], [@$b, $z0], [@$a, $z0]];
        push @t, [[$cx, $cy, $z1], [@$a1, $z1], [@$b1, $z1]];
        push @t, [[@$a, $z0], [@$b, $z0], [@$b1, $z1]], [[@$a, $z0], [@$b1, $z1], [@$a1, $z1]];
    }
    return @t;
}

# a prism along x (x0 .. x1) over a convex polygon in (y, z); faces turned outward from its centre
sub _xprism ($x0, $x1, @yz) {
    my $n = @yz;
    my ($cy, $cz) = (0, 0); $cy += $_->[0] / $n, $cz += $_->[1] / $n for @yz;
    my @c = ([($x0 + $x1) / 2, $cy, $cz]);
    my @t;
    my $out = sub (@p) {                                    # flip the triangle when its normal points inward
        my @u = map { $p[1][$_] - $p[0][$_] } 0 .. 2; my @v = map { $p[2][$_] - $p[0][$_] } 0 .. 2;
        my @nm = ($u[1] * $v[2] - $u[2] * $v[1], $u[2] * $v[0] - $u[0] * $v[2], $u[0] * $v[1] - $u[1] * $v[0]);
        my $d = 0; $d += $nm[$_] * ($p[0][$_] - $c[0][$_]) for 0 .. 2;
        push @t, $d < 0 ? [$p[0], $p[2], $p[1]] : [@p];
    };
    for my $i (1 .. $n - 2) {
        $out->(map { [$x0, @$_] } @yz[0, $i, $i + 1]);
        $out->(map { [$x1, @$_] } @yz[0, $i, $i + 1]);
    }
    for my $i (0 .. $n - 1) {
        my ($a, $b) = ($yz[$i], $yz[($i + 1) % $n]);
        $out->([$x0, @$a], [$x1, @$a], [$x1, @$b]);
        $out->([$x0, @$a], [$x1, @$b], [$x0, @$b]);
    }
    return @t;
}

# where row E's islands sit: centres along x, a 2 mm gap between them
sub _island_x () {
    my ($x, @c) = (3);
    for my $a (@ISLAND_MM2) { my $s = sqrt $a; push @c, $x + $s / 2; $x += $s + 2 }
    return @c;
}

sub _write_stl ($path, $tris) {
    open my $fh, '>:raw', $path or _refuse("cannot write '$path': $!");
    print $fh "stl2goo calibration plate v$VERSION_CALIB" . ("\0" x (80 - length "stl2goo calibration plate v$VERSION_CALIB")), pack('V', scalar @$tris);
    print $fh pack('f<3', 0, 0, 0), pack('f<9', map { @$_ } @$_), "\0\0" for @$tris;
    close $fh or _refuse("cannot write '$path': $!");
}

# the features and the mesh; every value is in calib.json so apply() can check the answer
sub plate () {
    my (@t, @feat, @cuts);
    push @t, _box(0, 0, 0, $SIZE[0], $SIZE[1], 2);           # the base on the plate
    for my $k (0 .. $#CANTILEVER_MM) {                       # row A
        my $x = $X0 + $PITCH * $k;
        my $L = $CANTILEVER_MM[$k];
        push @t, _box($x, 3, 1.5, $x + 3, 6, 10);            # the post (into the base)
        push @t, _box($x + 0.5, 5.9, 8, $x + 2.5, 6 + $L, 9.5);  # the arm, its underside at z 8
        push @feat, { id => "A" . ($k + 1), kind => 'cantilever', value_mm => $L, at => [$x + 1.5, 4.5] };
    }
    push @t, _box(60, 3, 1.5, 66, 9, 12);                   # the key block (right end of row A)
    for my $k (0 .. $#PIN_D_MM) {                            # row B
        my $x = $X0 + 1.5 + $PITCH * $k;
        push @t, _pin($x, 22, $PIN_D_MM[$k] / 2, 1.5, 8);
        push @feat, { id => "B" . ($k + 1), kind => 'pin', value_mm => $PIN_D_MM[$k], at => [$x, 22] };
    }
    push @t, _box(2, 26, 1.5, 52, 32, 4);                    # row C pad
    for my $k (0 .. $#HOLE_D_MM) {
        my $x = $X0 + 1.5 + $PITCH * $k;
        push @cuts, [$x, 29, -1, $x, 29, 5, $HOLE_D_MM[$k] / 2];
        push @feat, { id => "C" . ($k + 1), kind => 'hole', value_mm => $HOLE_D_MM[$k], at => [$x, 29] };
    }
    for my $k (0 .. $#SLOPE_DEG) {                           # row D
        my $x = $X0 + $PITCH * $k;
        my $rise = 6 * sin($SLOPE_DEG[$k] * 3.14159265358979 / 180) / cos($SLOPE_DEG[$k] * 3.14159265358979 / 180);
        push @t, _box($x, 35, 1.5, $x + 3, 38, 10);          # the post
        push @t, _xprism($x + 0.5, $x + 2.5, [37.9, 3], [44, 3 + $rise], [44, 10], [37.9, 10]);   # underside from z 3 at the post, rising
        push @feat, { id => "D" . ($k + 1), kind => 'ramp', value_deg => $SLOPE_DEG[$k], at => [$x + 1.5, 36.5] };
    }
    my @ix = _island_x();
    for my $k (0 .. $#ISLAND_MM2) {                          # row E
        my ($x, $h) = ($ix[$k], sqrt($ISLAND_MM2[$k]) / 2);
        push @t, _pin($x, 55, 0.5, 1.5, 4.5, 12);             # shaft 1 mm
        push @t, _pin($x, 55, 0.5, 4.5, 6.1, 12, $ISLAND_TIP_D / 2);   # tip cone to 0.4 mm, 0.1 mm into the island
        push @t, _box($x - $h, 55 - $h, 6, $x + $h, 55 + $h, 7);
        push @feat, { id => "E" . ($k + 1), kind => 'island', value_mm2 => $ISLAND_MM2[$k], at => [$x, 55] };
    }
    for my $k (0 .. $#WALL_MM) {                             # row F (right of rows B and C)
        my $x = 55 + 3 * $k;
        push @t, _box($x, 15, 1.5, $x + $WALL_MM[$k], 24, 8);
        push @feat, { id => "F" . ($k + 1), kind => 'wall', value_mm => $WALL_MM[$k], at => [$x + $WALL_MM[$k] / 2, 19.5] };
    }
    return (\@t, \@feat, \@cuts);
}

sub _sha256_file ($path) {
    open my $fh, '<:raw', $path or _refuse("cannot read '$path': $!");
    my $d = Digest::SHA->new(256); $d->addfile($fh); return $d->hexdigest;
}
sub _write_json ($path, $obj) {
    open my $fh, '>:raw', "$path.tmp" or _refuse("cannot write $path: $!");
    print $fh $JSON->encode($obj); close $fh or _refuse("cannot write $path: $!");
    rename "$path.tmp", $path or _refuse("cannot write $path: $!");
}
sub _read_json ($path) {
    open my $fh, '<:raw', $path or _refuse("cannot read '$path': $!");
    local $/; my $j = eval { JSON::PP->new->decode(<$fh>) };
    _refuse("'$path' is not valid JSON") unless $j;
    return $j;
}

# make(dir => D, name => N, printer, resin, layer_mm, params, created) -> result
sub make (%o) {
    my $p = $o{params};
    my $name = $o{name} // join('-', 'calib', $o{resin}, $p->{layer_mm});
    _refuse("the name must be letters, digits, '.', '_' or '-': $name") unless $name =~ m/\A[A-Za-z0-9_-][A-Za-z0-9._-]{0,63}\z/;
    _refuse("--dir '$o{dir}' does not exist") unless -d $o{dir};
    my $jd = "$o{dir}/$name";
    mkdir $jd or _refuse("cannot make '$jd': $!") unless -d $jd;
    my ($tris, $feat, $cuts) = plate();
    my $stl = "$jd/calib.stl";
    _write_stl($stl, $tris);
    my $inst = STLSlicer::Plate::plan($p, [{ stl => $stl, copies => 1, rotate => [0, 0, 0] }],
        info => sub ($s, $rot) { STLSlicer::mesh_info($s, $rot) });
    my $in = $inst->[0];
    $p->{created} = $o{created};
    my $goo = "$jd/$name.goo";
    my $st = STLSlicer::_slice_parts($goo, $p, [{ stl => $stl, cuts => $cuts, place => { at_x => $in->{at}[0], at_y => $in->{at}[1], z_mm => $in->{z_mm} } }]);
    my $c = {
        version => $VERSION_CALIB, name => $name, engine => $STLSlicer::VERSION, created => $o{created},
        printer => $o{printer}, resin => $o{resin}, layer_mm => 0 + $p->{layer_mm},
        exposure_s => 0 + $p->{exposure_s}, bottom_exposure_s => 0 + $p->{bottom_exposure_s}, exposure_source => $p->{exposure_source},
        at => [map { 0 + sprintf('%.4f', $_) } @{ $in->{at} }], size_mm => [@SIZE],
        stl_sha256 => _sha256_file($stl), goo_sha256 => _sha256_file($goo),
        layers => $st->{layers}, print_time_s => int($st->{print_time_s} + 0.5),
        resin_ml => 0 + sprintf('%.2f', $st->{volume_mm3} / 1000),
        features => $feat,
        answer => { cantilever_mm => [@CANTILEVER_MM], pin_d_mm => [@PIN_D_MM], hole_d_mm => [@HOLE_D_MM],
                    slope_deg => [@SLOPE_DEG], island_mm2 => [@ISLAND_MM2], plate => [@PLATE] },
        island_tip_d_mm => $ISLAND_TIP_D,
    };
    _write_json("$jd/calib.json", $c);
    report("$jd/report.html", $c);
    return { job => $jd, name => $name, goo => $goo, sha256 => $c->{goo_sha256}, layers => $c->{layers},
             print_time => sprintf('%dh%02dm', int($c->{print_time_s} / 3600), int($c->{print_time_s} % 3600 / 60)),
             resin_ml => $c->{resin_ml}, features => scalar @$feat, report => "$jd/report.html",
             next => "print $name.goo, photograph the plate from above (rows A to E as in report.html), then give what survived to calibrate --job with --survived" };
}

# --- the report: a drawing with every feature labelled -----------------------
sub _esc ($s) { my $t = "$s"; $t =~ s/&/&amp;/g; $t =~ s/</&lt;/g; $t =~ s/>/&gt;/g; $t =~ s/"/&quot;/g; $t }

sub svg ($c) {
    my $k = 10;                                    # px per mm
    my ($W, $H) = map { $_ * $k } @{ $c->{size_mm} // [70, 34] }[0, 1];
    my $y = sub ($mm) { $H - $mm * $k };           # +y up, as seen from above the plate
    my @s = (qq{<svg xmlns="http://www.w3.org/2000/svg" viewBox="-20 -20 } . ($W + 40) . ' ' . ($H + 40) . qq{" width="} . ($W + 40) . qq{">},
             qq{<rect x="0" y="0" width="$W" height="$H" fill="#ddd" stroke="#555"/>});
    push @s, sprintf('<rect x="%d" y="%d" width="%d" height="%d" fill="#444"/>', 60 * $k, $y->(9), 6 * $k, 6 * $k);
    push @s, sprintf('<text x="%d" y="%d" font-size="14" fill="#fff">key</text>', 60 * $k + 6, $y->(6));
    push @s, sprintf('<rect x="%d" y="%d" width="%d" height="%d" fill="#bbb" stroke="#777"/>', 2 * $k, $y->(32), 50 * $k, 6 * $k);
    for my $f (@{ $c->{features} }) {
        my ($fx, $fy) = @{ $f->{at} };
        if ($f->{kind} eq 'cantilever') {
            push @s, sprintf('<rect x="%.0f" y="%.0f" width="%d" height="%d" fill="#666"/>', ($fx - 1.5) * $k, $y->(6), 3 * $k, 3 * $k);
            push @s, sprintf('<rect x="%.0f" y="%.0f" width="%d" height="%.0f" fill="#999"/>', ($fx - 1) * $k, $y->(6 + $f->{value_mm}), 2 * $k, $f->{value_mm} * $k);
        } elsif ($f->{kind} eq 'pin') {
            push @s, sprintf('<circle cx="%.0f" cy="%.0f" r="%.1f" fill="#333"/>', $fx * $k, $y->($fy), $f->{value_mm} / 2 * $k + 1);
        } elsif ($f->{kind} eq 'ramp') {
            push @s, sprintf('<rect x="%.0f" y="%.0f" width="%d" height="%d" fill="#666"/>', ($fx - 1.5) * $k, $y->(38), 3 * $k, 3 * $k);
            push @s, sprintf('<rect x="%.0f" y="%.0f" width="%d" height="%d" fill="#999"/>', ($fx - 1) * $k, $y->(44), 2 * $k, 6 * $k);
        } elsif ($f->{kind} eq 'wall') {
            push @s, sprintf('<rect x="%.0f" y="%.0f" width="%.1f" height="%d" fill="#333"/>', ($fx - $f->{value_mm} / 2) * $k, $y->(24), $f->{value_mm} * $k, 9 * $k);
        } elsif ($f->{kind} eq 'island') {
            my $h = sqrt($f->{value_mm2}) / 2;
            push @s, sprintf('<rect x="%.0f" y="%.0f" width="%.0f" height="%.0f" fill="#999" stroke="#555"/>', ($fx - $h) * $k, $y->($fy + $h), 2 * $h * $k, 2 * $h * $k);
            push @s, sprintf('<circle cx="%.0f" cy="%.0f" r="2" fill="#333"/>', $fx * $k, $y->($fy));
        } else {
            push @s, sprintf('<circle cx="%.0f" cy="%.0f" r="%.1f" fill="#fff" stroke="#333"/>', $fx * $k, $y->($fy), $f->{value_mm} / 2 * $k);
        }
        my $ly = { cantilever => $y->(2), pin => $y->(19.5), hole => $y->(25), ramp => $y->(34), island => $y->(47.5), wall => $y->($f->{id} =~ m/[1357]\z/ ? 13 : 11) }->{ $f->{kind} };
        my $val = $f->{value_mm} // ($f->{kind} eq 'ramp' ? "$f->{value_deg}&#176;" : "$f->{value_mm2}");
        push @s, sprintf('<text x="%.0f" y="%.0f" font-size="12" text-anchor="middle">%s %s</text>', $fx * $k, $ly + 4, $f->{id}, $val);
    }
    push @s, sprintf('<text x="-16" y="%.0f" font-size="16">A</text>', $y->(4.5) + 5),
             sprintf('<text x="-16" y="%.0f" font-size="16">B</text>', $y->(22) + 5),
             sprintf('<text x="-16" y="%.0f" font-size="16">C</text>', $y->(29) + 5);
    push @s, sprintf('<text x="-16" y="%.0f" font-size="16">D</text>', $y->(39) + 5),
             sprintf('<text x="-16" y="%.0f" font-size="16">E</text>', $y->(55) + 5) if grep { $_->{kind} eq 'island' } @{ $c->{features} };
    push @s, sprintf('<text x="%d" y="%.0f" font-size="16">F</text>', 52 * $k, $y->(19.5) + 5) if grep { $_->{kind} eq 'wall' } @{ $c->{features} };
    push @s, '</svg>';
    return join("\n", @s);
}

sub report ($path, $c, $applied = undef) {
    my $size = sub ($f) { defined $f->{value_mm} ? "$f->{value_mm} mm" : defined $f->{value_deg} ? "$f->{value_deg} deg" : "$f->{value_mm2} mm2" };
    my $rows = join '', map { sprintf '<tr><td>%s</td><td>%s</td><td>%s</td></tr>', _esc($_->{id}), _esc($_->{kind}), _esc($size->($_)) } @{ $c->{features} };
    my $v2 = grep { $_->{kind} eq 'island' } @{ $c->{features} };
    my $de = !$v2 ? '' : <<"LI";
<li><b>Row D</b> (ramps 10&ndash;45&deg;): the shallowest ramp whose underside came out smooth and whole, with every steeper ramp whole too.</li>
<li><b>Row E</b> (islands 4&ndash;144 mm&sup2; on one $ISLAND_TIP_D mm tip each): the largest island still on its tip, with every smaller one there too.</li>
LI
    $de .= "<li><b>Row F</b> (walls 0.2&ndash;1.2 mm): the thinnest wall that stands whole to full height, with every thicker wall whole too.</li>\n"
        if grep { $_->{kind} eq 'wall' } @{ $c->{features} };
    my $done = '';
    if ($applied) {
        $done = '<h2>Applied</h2><ul>' . join('', map { '<li>' . _esc($_) . '</li>' } @{ $applied->{changes} }) . '</ul>'
              . ($applied->{notes} ne '' ? '<p><b>Model notes</b> (its reading of the photo): ' . _esc($applied->{notes}) . '</p>' : '');
    }
    my $html = <<"HTML";
<!DOCTYPE html>
<html><head><meta charset="utf-8"><title>Calibration plate @{[ _esc($c->{name}) ]}</title>
<style>body{font-family:sans-serif;max-width:900px;margin:1em auto}table{border-collapse:collapse}td,th{border:1px solid #ccc;padding:2px 8px}</style></head><body>
<h1>Calibration plate: @{[ _esc($c->{resin}) ]} at @{[ _esc($c->{layer_mm}) ]} mm on @{[ _esc($c->{printer}) ]}</h1>
<p>Exposure @{[ _esc($c->{exposure_s}) ]} s (bottom @{[ _esc($c->{bottom_exposure_s}) ]} s), from: @{[ _esc($c->{exposure_source}) ]}.
@{[ _esc($c->{layers}) ]} layers, about @{[ sprintf('%dh%02dm', int($c->{print_time_s} / 3600), int($c->{print_time_s} % 3600 / 60)) ]}, @{[ _esc($c->{resin_ml}) ]} ml.</p>
<h2>What to check</h2>
<p>Print it as it is: the arms, pins, ramps and islands have no supports on purpose, and the longer, thinner, shallower and larger ones are meant to fail.
After washing, take one photo from straight above, the tall key block at the top right as in the drawing.</p>
<ul>
<li><b>Row A</b> (arms 1&ndash;10 mm): the longest arm that came out flat and whole, with every shorter arm whole too.</li>
<li><b>Row B</b> (pins 0.3&ndash;1.5 mm): the thinnest pin that stands to full height, with every thicker pin standing too.</li>
<li><b>Row C</b> (holes 0.5&ndash;2.5 mm): the smallest hole you can see light through, with every bigger hole open too.</li>
$de<li><b>The plate</b>: ok; <i>under</i> (soft, missing or rough features, the base came off the plate partly);
<i>over</i> (holes closed, edges bloated, arms thick); <i>adhesion</i> (the base did not stick to the build plate).</li>
</ul>
@{[ svg($c) ]}
<h2>Features</h2><table><tr><th>id</th><th>kind</th><th>size</th></tr>$rows</table>
$done
</body></html>
HTML
    open my $fh, '>:raw', $path or _refuse("cannot write '$path': $!");
    print $fh $html; close $fh or _refuse("cannot write '$path': $!");
}

# --- apply what survived ----------------------------------------------------
sub _pick ($what, $v, $list) {
    return undef if defined $v && $v eq 'none';
    _refuse("survived: $what is missing", [@$list, 'none']) unless defined $v;
    my $m;
    ($m) = grep { abs($_ - $v) < 1e-9 } @$list if !ref $v && $v =~ m/\A\d+(?:\.\d+)?\z/;
    _refuse("survived: $what $v is not on the plate", [@$list, 'none']) unless defined $m;
    return $m;
}

# apply(job => D, survived => {...}, profiles => Profile, date => 'YYYY-MM-DD') -> result
sub apply (%o) {
    my $jd = $o{job};
    my $c = _read_json("$jd/calib.json");
    my $ver = $c->{version} // 0;
    _refuse("calib.json version $ver is not supported") unless $ver >= 1 && $ver <= 3;
    my $s = $o{survived};
    _refuse('survived must be an object: {"cantilever_mm":4,"pin_d_mm":0.5,"hole_d_mm":0.8,'
            . ($ver >= 2 ? '"slope_deg":30,"island_mm2":36,' : '') . ($ver >= 3 ? '"wall_mm":0.5,' : '') . '"plate":"ok","notes":"..."}')
        unless ref $s eq 'HASH';
    my %known = map { $_ => 1 } qw(cantilever_mm pin_d_mm hole_d_mm plate notes), ($ver >= 2 ? qw(slope_deg island_mm2) : ()), ($ver >= 3 ? qw(wall_mm) : ());
    my @bad = grep { !$known{$_} } sort keys %$s;
    _refuse("survived: unknown key '$bad[0]'", [sort keys %known]) if @bad;
    my $plate = $s->{plate} // _refuse('survived: plate is missing', [@PLATE]);
    _refuse("survived: plate '$plate' is not one of " . join(', ', @PLATE), [@PLATE]) unless grep { $_ eq $plate } @PLATE;
    my $notes = defined $s->{notes} ? "$s->{notes}" : '';
    _refuse('survived: notes are too long (at most 2000 characters)') if length $notes > 2000;
    my $prof = $o{profiles};
    my $rs = $prof->resin($c->{resin});
    my $fam = $rs->{families}{ $c->{printer} } // _refuse("resin '$c->{resin}' has no settings for '$c->{printer}' any more");
    my ($key) = grep { abs($_ - $c->{layer_mm}) < 1e-6 } keys %{ $fam->{layers} // {} };
    _refuse("resin '$c->{resin}' has no $c->{layer_mm} mm layer any more") unless defined $key;
    my $L = $fam->{layers}{$key};
    _refuse("the resin's exposure changed since this plate was made ($L->{exposure_s} s, the plate has $c->{exposure_s} s): make a new plate",
            ["calibrate --printer $c->{printer} --resin $c->{resin} --layer $c->{layer_mm}"]) if abs($L->{exposure_s} - $c->{exposure_s}) > 1e-9;
    my $date = $o{date} // strftime('%Y-%m-%d', gmtime);
    my (@changes, @warn);
    my %rec = (date => $date, plate => $c->{name}, goo_sha256 => $c->{goo_sha256}, layer_mm => 0 + $c->{layer_mm},
               printer => $c->{printer}, exposure_s => 0 + $c->{exposure_s}, result => $plate, ($notes ne '' ? (notes => $notes) : ()));
    if ($plate eq 'ok') {
        # the features only mean something on a plate that printed right
        my $cant = _pick('cantilever_mm', $s->{cantilever_mm}, \@CANTILEVER_MM);
        my $pin  = _pick('pin_d_mm', $s->{pin_d_mm}, \@PIN_D_MM);
        my $hole = _pick('hole_d_mm', $s->{hole_d_mm}, \@HOLE_D_MM);
        my ($slope, $isl);
        if ($ver >= 2) {
            $slope = _pick('slope_deg', $s->{slope_deg}, \@SLOPE_DEG);
            $isl = _pick('island_mm2', $s->{island_mm2}, \@ISLAND_MM2);
            @rec{qw(slope_deg island_mm2)} = ($slope, $isl);
        }
        my $wall;
        if ($ver >= 3) { $wall = _pick('wall_mm', $s->{wall_mm}, \@WALL_MM); $rec{wall_mm} = $wall }
        @rec{qw(cantilever_mm pin_d_mm hole_d_mm)} = ($cant, $pin, $hole);
        $L->{calibrated} = "printed ok (calibration plate $c->{name}, $date)";
        push @changes, "exposure $c->{exposure_s} s at $c->{layer_mm} mm: confirmed by the plate";
        my $cl = defined $cant ? $cant : 0.5;
        push @warn, 'even the 1 mm arm failed: the cantilever limit is set to 0.5 mm (supports almost everywhere); check the exposure' unless defined $cant;
        my $was = ($rs->{supports} // {})->{cantilever_mm} // $rs->{support_model}{cantilever_max_mm};
        push @changes, "cantilever limit: $cl mm (was " . (defined $was ? "$was mm" : 'the 3 mm default') . ')';
        delete $rs->{supports}{cantilever_mm} if $rs->{supports};
        $rs->{support_model}{cantilever_max_mm} = 0 + $cl;
        my $tip = defined $pin ? ($pin > $TIP_D_MIN ? $pin : $TIP_D_MIN) : 1.5;
        push @warn, 'no pin stood: support tips set to 1.5 mm; check the exposure' unless defined $pin;
        $rs->{supports}{tip_d_mm} = 0 + $tip;
        push @changes, "support tip diameter: $tip mm" . (defined $pin && $pin < $TIP_D_MIN ? " (the $pin mm pin stood; tips stay at $TIP_D_MIN mm for strength)" : '');
        if (defined $hole) {
            $rs->{support_model}{hole_min_d_mm} = 0 + $hole;
            push @changes, "smallest open hole: $hole mm";
        } else {
            $rs->{support_model}{hole_min_d_mm} = 3;
            push @warn, 'no hole stayed open: holes under 3 mm are expected to close (over-exposed?)';
            push @changes, 'smallest open hole: none on the plate (set 3 mm)';
        }
        if ($ver >= 3) {
            # row F: plans name walls thinner than the thinnest that stood
            my $wm = defined $wall ? $wall : 1.5;
            push @warn, 'no wall stood: walls under 1.5 mm are named in plans; check the exposure' unless defined $wall;
            my $was = $rs->{support_model}{wall_min_mm};
            $rs->{support_model}{wall_min_mm} = 0 + $wm;
            push @changes, "smallest wall: $wm mm (was " . (defined $was ? "$was mm" : 'the 0.6 mm default') . ')';
        }
        if ($ver >= 2) {
            # row D: overhangs shallower than the shallowest clean ramp get supports
            my $sd = defined $slope ? $slope : 50;
            push @warn, 'even the 45 deg ramp failed: overhangs under 50 deg get supports; check the exposure' unless defined $slope;
            my $was = $rs->{support_model}{overhang_min_deg};
            $rs->{support_model}{overhang_min_deg} = 0 + $sd;
            push @changes, "shallowest overhang without supports: $sd deg (was " . (defined $was ? "$was deg" : 'the 25 deg default') . ')';
            # row E: a tip of area a held an island of area A through the peel; plans keep a safety factor on that
            my $ta = 3.14159265358979 * ($ISLAND_TIP_D / 2) ** 2;
            if (defined $isl) {
                my $k = 0 + sprintf('%.5f', $ISLAND_SAFETY * $ta / $isl);
                $rs->{supports}{tip_area_per_load} = $k;
                push @changes, sprintf('support tip area per area held: %s (a %.1f mm tip held %s mm2; x%d safety)', $k, $ISLAND_TIP_D, $isl, $ISLAND_SAFETY);
            } else {
                my $k = 0 + sprintf('%.5f', $ISLAND_SAFETY * $ta / 2);
                $rs->{supports}{tip_area_per_load} = $k;
                push @warn, 'no island held: lifted parts get many more tips; check the exposure';
                push @changes, "support tip area per area held: $k (no island held)";
            }
        }
    } else {
        # a plate that printed wrong: change the exposure, keep the constants
        for (qw(cantilever_mm pin_d_mm hole_d_mm slope_deg island_mm2 wall_mm)) { push @warn, "$_ ignored: the plate did not print right" if defined $s->{$_} }
        my $f = { under => 1.15, over => 0.87, adhesion => 1.25 }->{$plate};
        if ($plate eq 'adhesion') {
            my $b = $fam->{bottom}{exposure_s};
            my $nb = 0 + sprintf('%.1f', $b * $f);
            $fam->{bottom}{exposure_s} = $nb;
            push @changes, "bottom exposure $b -> $nb s (the base did not stick)";
        } else {
            my $e = $L->{exposure_s};
            my $ne = 0 + sprintf('%.1f', $e * $f);
            $ne = $e + ($f > 1 ? 0.1 : -0.1) if $ne == $e;
            $L->{exposure_s} = $ne;
            push @changes, "exposure at $c->{layer_mm} mm $e -> $ne s (" . ($plate eq 'under' ? 'under-exposed' : 'over-exposed') . ')';
        }
        $L->{calibrated} = "adjusted after calibration plate $c->{name} ($plate, $date), not printed yet";
        push @warn, 'print a new calibration plate with the changed exposure';
    }
    push @{ $rs->{calibration} }, \%rec;
    # the changed profile must still work, as a job would use it
    my $np = eval { $prof->_params_with($c->{printer}, $rs, $c->{layer_mm}) } or do {
        my $e = $@; _refuse('the calibrated profile does not work: ' . (ref $e ? $e->{reason} : $e));
    };
    push @warn, STLSlicer::Profile::datasheet_warnings($np);
    my $path = $prof->save_resin($c->{resin}, $rs);
    my $applied = { changes => \@changes, notes => $notes };
    $c->{applied} = { %rec, changes => \@changes, warnings => \@warn, profile => $path };
    _write_json("$jd/calib.json", $c);
    report("$jd/report.html", $c, $applied);
    return { job => $jd, resin => $c->{resin}, profile => $path, result => $plate, changes => \@changes, warnings => \@warn,
             report => "$jd/report.html",
             next => $plate eq 'ok' ? "the resin '$c->{resin}' is calibrated at $c->{layer_mm} mm; plan again to use it"
                                    : "make and print a new calibration plate: calibrate --printer $c->{printer} --resin $c->{resin} --layer $c->{layer_mm}" };
}

1;
