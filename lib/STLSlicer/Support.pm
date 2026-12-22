package STLSlicer::Support;
# Supports for one part in its chosen orientation (PLAN.md §5.5, M4 v0).
#
# The engine (src/support.c) plans the points (islands, cantilever beyond the
# limit, long shallow overhangs), builds them as meshes and checks the
# supported part with the same measures as the orientation step, on the same
# grid. This module decides the lift: first on the plate (supports only where
# needed, the part's own base holds it), and when that is not clean (a weak
# base, resin trapped against the plate, something still unsupported), lifted
# on a raft. The supported part is written as a binary STL in the job dir and
# sliced like any other part. Deterministic: same inputs, same file.
use v5.36;
use STLSlicer;
use STLSlicer::Orient;
use STLSlicer::Plate;
use POSIX ();

# defaults; a resin profile may override any of them under "supports"
our %OPT = (
    lift_mm        => 5.0,    # when lifted: part bottom above the plate
    raft_mm        => 1.0,
    raft_margin_mm => 2.0,
    tip_d_mm       => 0.4,    # contact diameter on the part
    tip_len_mm     => 2.0,
    tip_depth_mm   => 0.2,
    shaft_d_mm     => 1.0,
    base_d_mm      => 3.0,
    base_len_mm    => 1.0,
    cantilever_mm  => 3.0,    # the same limit as the orientation flags
    # peel load (lifted parts hang on their tips): total tip area >= this x the
    # peak peel area (solid + cups). 0.002 = peel ~0.01 N/mm2, x2 safety, over a
    # green-state strength of ~10 N/mm2: a first guess for the calibration loop
    tip_area_per_load => 0.002,
);

sub options ($params) {
    my %o = %OPT;
    my $prof = $params->{supports} // {};
    for my $k (sort keys %$prof) { $o{$k} = $prof->{$k} + 0 if exists $OPT{$k} }
    return \%o;
}

sub _r1 ($v) { 0 + sprintf('%.1f', $v) }
sub _r2 ($v) { 0 + sprintf('%.2f', $v) }

# supports for $stl turned by the candidate $cand; writes $out_stl.
# Returns { clean, lift_mm, points => N, by_reason => {...}, on_part, raft_mm2,
#           support_ml, check => {flags, metrics, risks, hours}, tried => [...], stl => $out_stl }
sub for_part ($stl, $cand, $params, $out_stl) {
    my $o = options($params);
    my $rot = STLSlicer::Plate::rotation_matrix($cand->{rotate});
    # long shallow overhangs only get tips when they are over the flag limit (the whistle printed with 474 mm2)
    my $slope = ($cand->{metrics}{shallow_mm2} // 0) >= $STLSlicer::Orient::T{shallow_mm2} ? 25 : 0;
    my @lifts = $cand->{flags}{weak_base} ? ($o->{lift_mm}) : (0, $o->{lift_mm});
    my ($best, @tried);
    my $vol0 = STLSlicer::mesh_info($stl, $rot)->{volume_mm3};
    for my $lift (@lifts) {
        my %so = (%$o, lift_mm => $lift, slope_deg => $slope);
        delete $so{tip_area_per_load};
        if ($lift > 0) {
            my $tip_mm2 = 3.14159265358979 * ($o->{tip_d_mm} / 2) ** 2;
            $so{min_tips} = POSIX::ceil(($cand->{metrics}{peak_load_mm2} // 0) * $o->{tip_area_per_load} / $tip_mm2 - 1e-9);
        }
        my $r = STLSlicer::_supports($stl, $rot, \%so, { cantilever_mm => $o->{cantilever_mm} }, $out_stl);
        my $j = STLSlicer::Orient::judge($r->{check}, $params);
        my $clean = !$j->{flags}{needs_supports} && !$j->{flags}{needs_drains} && !$j->{flags}{weak_base};
        my $i = $r->{info};
        my $res = {
            clean => $clean ? 1 : 0, lift_mm => _r2($i->{lift_mm}), points => $i->{points},
            by_reason => { map { ($_ => $i->{$_}) } qw(island cantilever shallow base peel) },
            on_part => $i->{on_part}, raft_mm2 => _r1($i->{raft_mm2}), cell_mm => _r2($i->{cell_mm}),
            support_ml => _r2(($i->{volume_mm3} - $vol0) / 1000),
            check => { flags => $j->{flags}, risks => $j->{risks}, hours => $j->{hours}, metrics => STLSlicer::Orient::metrics_out($r->{check}) },
            stl => $out_stl,
            points_list => [map { { at => [_r2($_->{x}), _r2($_->{y})], z_top => _r2($_->{z_top}), reason => $_->{reason}, on_part => $_->{on_part} } } @{ $r->{points} }],
        };
        push @tried, { lift_mm => $res->{lift_mm}, points => $res->{points}, clean => $res->{clean},
                       flags => { map { ($_ => $j->{flags}{$_}) } qw(needs_supports needs_drains weak_base) } };
        $best = $res;
        last if $clean;
    }
    # the file on disk is the last attempt's, which is the one returned
    $best->{tried} = \@tried;
    return $best;
}

1;
