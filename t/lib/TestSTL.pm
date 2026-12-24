package TestSTL;
# Write small binary STL test meshes.
use v5.36;
use Exporter 'import';
our @EXPORT_OK = qw(box_tris frame_tris write_stl run_cli);
use JSON::PP ();

# 12 triangles of an axis-aligned box, outward normals (CCW seen from outside); $inward flips them
sub box_tris ($x0, $y0, $z0, $x1, $y1, $z1, $inward = 0) {
    my @v = ([$x0,$y0,$z0],[$x1,$y0,$z0],[$x1,$y1,$z0],[$x0,$y1,$z0],[$x0,$y0,$z1],[$x1,$y0,$z1],[$x1,$y1,$z1],[$x0,$y1,$z1]);
    my @f = ([0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],[1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]);
    return map { my @t = @$_; @t = reverse @t if $inward; [map { $v[$_] } @t] } @f;
}

sub write_stl ($path, @tris) {
    open my $fh, '>:raw', $path or die "$path: $!";
    print $fh "\0" x 80, pack('V', scalar @tris);
    print $fh pack('f<3', 0, 0, 0), pack('f<9', map { @$_ } @$_), "\0\0" for @tris;
    close $fh or die;
}

# run bin/stl2goo, return (exit code, decoded JSON)
sub run_cli (@args) {
    my $out = '';
    my $pid = open(my $fh, '-|') // die "fork: $!";
    if (!$pid) { open STDERR, '>', '/dev/null'; exec $^X, 'bin/stl2goo', @args or exit 127 }
    { local $/; $out = <$fh> }
    close $fh;
    my $code = $? >> 8;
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
