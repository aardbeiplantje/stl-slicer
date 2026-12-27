package TestSTL;
# Write small binary STL test meshes.
use v5.36;
use Exporter 'import';
our @EXPORT_OK = qw(box_tris frame_tris sphere_tris write_stl run_cli run_bin read_stl_tris);
use JSON::PP ();

# 12 triangles of an axis-aligned box, outward normals (CCW seen from outside); $inward flips them
sub box_tris ($x0, $y0, $z0, $x1, $y1, $z1, $inward = 0) {
    my @v = ([$x0,$y0,$z0],[$x1,$y0,$z0],[$x1,$y1,$z0],[$x0,$y1,$z0],[$x0,$y0,$z1],[$x1,$y0,$z1],[$x1,$y1,$z1],[$x0,$y1,$z1]);
    my @f = ([0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]);
    return map { my @t = @$_; @t = reverse @t if $inward; [map { $v[$_] } @t] } @f;
}

# a UV sphere of radius r centred at (cx, cy, cz), outward facing
sub sphere_tris ($cx, $cy, $cz, $r, $nu = 96, $nv = 48) {
    my $pi = 4 * atan2(1, 1);
    my $pt = sub ($i, $j) { my ($th, $ph) = ($pi * $i / $nv, 2 * $pi * $j / $nu);
        [$cx + $r * sin($th) * cos($ph), $cy + $r * sin($th) * sin($ph), $cz + $r * cos($th)] };
    my @t;
    for my $i (0 .. $nv - 1) { for my $j (0 .. $nu - 1) {
        my ($a, $b, $c, $d) = ($pt->($i, $j), $pt->($i + 1, $j), $pt->($i + 1, $j + 1), $pt->($i, $j + 1));
        push @t, [$a, $b, $c] if $i < $nv - 1;   # at the poles one of the two is degenerate (a = d at the top, b = c at the bottom)
        push @t, [$a, $c, $d] if $i > 0;
    } }
    return @t;
}

# the triangles of a binary STL: [[x,y,z] x 3], ...
sub read_stl_tris ($path) {
    open my $fh, '<:raw', $path or die "$path: $!";
    my $b = do { local $/; <$fh> };
    my $n = unpack 'V', substr($b, 80, 4);
    return map { my @f = unpack 'f<12', substr($b, 84 + 50 * $_, 48); [[@f[3 .. 5]], [@f[6 .. 8]], [@f[9 .. 11]]] } 0 .. $n - 1;
}

sub write_stl ($path, @tris) {
    open my $fh, '>:raw', $path or die "$path: $!";
    print $fh "\0" x 80, pack('V', scalar @tris);
    print $fh pack('f<3', 0, 0, 0), pack('f<9', map { @$_ } @$_), "\0\0" for @tris;
    close $fh or die;
}

# run bin/stl2goo, return (exit code, decoded JSON)
# runs the CLI; a Perl warning on its stderr fails the calling test (the tool runner shows stderr to the user)
my $ERRN = 0;
sub run_cli (@args) { run_bin('bin/stl2goo', @args) }

# runs another bin/ script (the same guard and decoding); returns (exit code, decoded JSON)
sub run_bin ($bin, @args) {
    my $out = '';
    my $errf = "/tmp/stl2goo-test-$$-" . $ERRN++ . '.err';
    my $pid = open(my $fh, '-|') // die "fork: $!";
    if (!$pid) { open STDERR, '>', $errf or exit 127; exec $^X, $bin, @args or exit 127 }
    { local $/; $out = <$fh> }
    close $fh;
    my $code = $? >> 8;
    if (open my $e, '<', $errf) {
        my @w = grep { m/ at \S+ line \d+\.?$/ && !m/^stl2goo: / } <$e>;
        close $e;
        if (@w) { require Test::More; Test::More::fail("no Perl warnings from $bin $args[0]"); Test::More::diag(@w) }
    }
    unlink $errf;
    my $j = eval { JSON::PP->new->utf8->decode($out) };     # the CLI prints UTF-8
    return ($code, $j // { raw => $out });
}

# a manifold plate x0..x1, y0..y1, z0..z1 with one square through-hole hx0..hx1, hy0..hy1 (along z)
sub frame_tris ($x0, $y0, $x1, $y1, $hx0, $hy0, $hx1, $hy1, $z0, $z1) {
    my @O = ([$x0, $y0], [$x1, $y0], [$x1, $y1], [$x0, $y1]);
    my @H = ([$hx0, $hy0], [$hx1, $hy0], [$hx1, $hy1], [$hx0, $hy1]);
    my @t;
    for my $i (0 .. 3) {
        my $j = ($i + 1) % 4;
        my ($o0, $o1, $h0, $h1) = ($O[$i], $O[$j], $H[$i], $H[$j]);
        push @t, [[@$o0, $z1], [@$o1, $z1], [@$h1, $z1]], [[@$o0, $z1], [@$h1, $z1], [@$h0, $z1]];   # top
        push @t, [[@$o0, $z0], [@$h1, $z0], [@$o1, $z0]], [[@$o0, $z0], [@$h0, $z0], [@$h1, $z0]];   # bottom
        push @t, [[@$o0, $z0], [@$o1, $z0], [@$o1, $z1]], [[@$o0, $z0], [@$o1, $z1], [@$o0, $z1]];   # outer wall
        push @t, [[@$h1, $z0], [@$h0, $z0], [@$h0, $z1]], [[@$h1, $z0], [@$h0, $z1], [@$h1, $z1]];   # hole wall
    }
    return @t;
}

1;
