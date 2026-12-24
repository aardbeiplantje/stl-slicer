use v5.36;
use Test::More;
use lib 'blib/lib', 'blib/arch', 'lib', 't/lib';
use File::Path qw(make_path remove_tree);
use TestSTL qw(box_tris sphere_tris write_stl);
use STLSlicer;
use STLSlicer::Walls;
use STLSlicer::Job;
use STLSlicer::Profile;

# thin walls: solid thinner than the resin's smallest wall is named in the plan (kept as designed)
$ENV{STL2GOO_PROFILES} = 'profiles';
$ENV{SOURCE_DATE_EPOCH} = 1766400000;
my $T = 't/tmp16'; remove_tree($T); make_path("$T/slices");
my %m = (
    cube   => [box_tris(0, 0, 0, 20, 20, 20)],
    ball   => [sphere_tris(0, 0, 10, 10)],
    fin04  => [box_tris(0, 0, 0, 10, 10, 2), box_tris(0, 5, 2, 10, 5.4, 12)],
    fin08  => [box_tris(0, 0, 0, 10, 10, 2), box_tris(0, 5, 2, 10, 5.8, 12)],
    flange => [box_tris(8, 8, 0, 12, 12, 5), box_tris(0, 0, 5, 20, 20, 5.3)],
    plate  => [box_tris(0, 0, 0, 20, 20, 1)],
    # a wedge with a 20 deg edge: thin only along its last few tenths
    wedge  => [map { my $t = $_; [map { [$_->[0], $_->[1] * (1 - $_->[0] / 22), $_->[2]] } @$t] } box_tris(0, 0, 0, 20, 4, 10)],
);
my %w;
for my $k (sort keys %m) { write_stl("$T/$k.stl", @{ $m{$k} }); $w{$k} = STLSlicer::Walls::find("$T/$k.stl", undef, 0.6) }
is_deeply $w{$_}{regions}, [], "$_: no thin walls" for qw(cube ball fin08 plate);
my @f = @{ $w{fin04}{regions} };
is scalar @f, 1, 'a 0.4 mm fin: one thin wall';
is $f[0]{kind}, 'xy', '... across the layers';
cmp_ok abs($f[0]{t_mm} - 0.4), '<=', $w{fin04}{cell_mm} + 1e-9, "... $f[0]{t_mm} mm (to a cell, $w{fin04}{cell_mm} mm)";
cmp_ok abs($f[0]{height_mm} - 10), '<=', 0.2, "... $f[0]{height_mm} mm high";
cmp_ok abs($f[0]{mm3} - 40) / 40, '<', 0.3, "... $f[0]{mm3} mm3";
ok $f[0]{box}[1] >= 4.8 && $f[0]{box}[4] <= 5.6, '... where the fin is';
@f = @{ $w{flange}{regions} };
is scalar @f, 1, 'a 0.3 mm flange: one thin wall';
is $f[0]{kind}, 'z', '... along z';
cmp_ok abs($f[0]{t_mm} - 0.3), '<=', $w{flange}{cell_mm} + 1e-9, "... $f[0]{t_mm} mm";
cmp_ok abs($f[0]{mm2} - 384) / 384, '<', 0.05, "... $f[0]{mm2} mm2 (the flange less the post)";
is_deeply $w{wedge}{regions}, [], 'a wedge: its sharp edge is not a wall';
# a lower limit: the fin passes
is_deeply STLSlicer::Walls::find("$T/fin04.stl", undef, 0.3)->{regions}, [], 'with a 0.3 mm limit the 0.4 mm fin passes';
# rotated a quarter turn about x the fin lies flat: a thin plate along z
my $rx = STLSlicer::Plate::rotation_matrix([90, 0, 0]);
my $wr = STLSlicer::Walls::find("$T/fin04.stl", $rx, 0.6);
ok scalar(grep { $_->{kind} eq 'z' } @{ $wr->{regions} }), 'the fin turned flat: found along z';
my $r = STLSlicer::_thin_walls("$T/fin04.stl", undef, 0.6, 0);
is_deeply $r, STLSlicer::_thin_walls("$T/fin04.stl", undef, 0.6, 0), 'the same input gives the same spots';

# the plan: a risk and the regions; the resin's support_model.wall_min_mm sets the limit
my $P = STLSlicer::Profile->new->params('elegoo-saturn-4', 'default', 0.03);
my $J = STLSlicer::Job::inspect(parts => [{ stl => "$T/fin04.stl" }], name => 'fin', dir => "$T/slices", params => $P,
                                printer => 'elegoo-saturn-4', resin => 'default', created => '2026-01-01T00:00:00Z')->{job};
my $p = eval { STLSlicer::Job::plan(job => $J, params => $P, choices => { parts => [{ orient => "c0" }] }) } or die(ref $@ ? "$@->{reason} [@{ $@->{options} // [] }]" : $@);
is scalar @{ $p->{placed}[0]{thin_walls} }, 1, 'plan: the thin wall is listed';
my ($risk) = grep { /wall\(s\) thinner/ } @{ $p->{risks} };
like $risk, qr/part 0: 1 wall\(s\) thinner than 0\.6 mm \(a common limit for resin, not calibrated\)/, '... as a risk';
like $risk, qr/kept as designed/, '... the geometry is kept';
$p = STLSlicer::Job::plan(job => $J, params => { %$P, wall_min_mm => 0.3 }, choices => { parts => [{ orient => 'c0' }] });
is_deeply $p->{placed}[0]{thin_walls}, [], "with the resin's 0.3 mm smallest wall: none";
ok !grep({ /wall\(s\) thinner/ } @{ $p->{risks} }), '... and no risk';

remove_tree($T);
done_testing;
