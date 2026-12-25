package STLSlicer::Mesh;
# Mesh check and repair at inspect (PLAN.md §5.1; engine: src/check.c).
#
# What prints wrong is fixed: faces of a shell that face the wrong way, shells
# that are inside-out, gaps up to close_mm. Drops that do not change the print
# (degenerate and duplicate triangles, zero-thickness inner walls) are counted
# only, and such a mesh is used as given. Larger gaps and faces that cannot
# agree are reported, never invented over. A file whose size looks like inches,
# centimetres or metres gets a hint; the scale is the model's (or user's) call,
# given back as the part's "scale" at inspect.
use v5.36;
use STLSlicer;

our $CLOSE_MM = 2.0;          # gaps up to this perimeter are closed with a fan
our @SMALL_SCALES = ([25.4, 'inches'], [10, 'centimetres'], [1000, 'metres']);
our @LARGE_SCALES = ([0.1, 'tenths of a millimetre'], [0.001, 'micrometres']);
our $SMALL_MM = 5;            # largest side below this: maybe not millimetres
our $LARGE_MM = 1000;         # largest side above this: maybe not millimetres

sub _r2 ($v) { 0 + sprintf('%.2f', $v) }

# check($stl, scale => F, out => PATH) -> { changed, stl (out when changed), repaired => [...], problems => [...],
#   counts => {...}, size_mm, volume_ml }
sub check ($stl, %o) {
    my $scale = $o{scale} // 1;
    die { reason => "scale must be a number from 0.001 to 1000 (got $scale)" } unless $scale =~ m/\A\d+(?:\.\d+)?(?:[eE][-+]?\d+)?\z/ && $scale >= 0.001 && $scale <= 1000;
    my $c = STLSlicer::_mesh_check($stl, { scale => $scale, close_mm => $CLOSE_MM }, $o{out});
    my (@rep, @prob);
    push @rep, sprintf('scaled by %g', $scale) if $scale != 1;
    push @rep, sprintf('%d face(s) turned to agree with the rest of their shell', $c->{faces_flipped}) if $c->{faces_flipped};
    push @rep, sprintf('%d inside-out shell(s) turned around', $c->{shells_flipped}) if $c->{shells_flipped};
    push @rep, sprintf('%d small gap(s) closed (%.2f mm of edge in all)', $c->{loops_closed}, $c->{closed_mm}) if $c->{loops_closed} > $c->{tiny_closed};
    push @rep, sprintf('%d face(s) given twice, once each way, on the surface: one copy kept (both together would leave a hole)', $c->{pairs_kept}) if $c->{pairs_kept};
    my $left = $c->{loops} - $c->{loops_closed};
    push @prob, sprintf('%d gap(s) in the surface left open (%.1f mm of open edge, the longest %.1f mm): the part may slice with holes or streaks there; the file needs fixing in a CAD or mesh tool',
                        $left, $c->{open_mm}, $c->{largest_open_mm}) if $left > 0;
    push @prob, sprintf('%d edge(s) where the faces cannot agree on a side (a twisted surface): it may slice wrongly there', $c->{nonorientable_edges})
        if $c->{nonorientable_edges};
    push @prob, sprintf('%d separate shells: too many to work out which lie inside which, so their facing was left as given', $c->{shells})
        if $c->{nesting_skipped};
    my $size = [map { _r2($c->{max}[$_] - $c->{min}[$_]) } 0 .. 2];
    return { changed => $c->{changed} ? 1 : 0, ($c->{changed} && $o{out} ? (stl => $o{out}) : ()),
             repaired => \@rep, problems => \@prob, size_mm => $size, volume_ml => _r2($c->{volume_mm3} / 1000),
             counts => { map { ($_ => 0 + $c->{$_}) } qw(tris_in tris_out shells degenerate duplicate inner_pairs open_edges nonmanifold_edges
                                                        faces_flipped shells_flipped loops loops_closed tiny_closed pairs_kept cavities nested nonorientable_edges nesting_skipped) } };
}

# a hint when the size does not look like millimetres: { why, options => [ { scale, units, size_mm, fits } ] } or undef
sub units_hint ($size, $params) {
    my ($mx) = sort { $b <=> $a } @$size;
    my $list = $mx < $SMALL_MM ? \@SMALL_SCALES : $mx > $LARGE_MM ? \@LARGE_SCALES : return undef;
    my @opt = map { my ($f, $u) = @$_; my @s = map { _r2($_ * $f) } @$size;
                    my @lim = sort { $b <=> $a } @$params{qw(size_x size_y size_z)}; my @ss = sort { $b <=> $a } @s;
                    { scale => $f, units => $u, size_mm => \@s, fits => ($ss[0] <= $lim[0] && $ss[1] <= $lim[1] && $ss[2] <= $lim[2]) ? JSON::PP::true : JSON::PP::false } } @$list;
    return { why => sprintf('the part is %s mm; if the file is not in millimetres, inspect again with the part\'s "scale"', join(' x ', @$size)), options => \@opt };
}

1;
