use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use lib 'blib/lib', 'blib/arch', 'lib', 't/lib';
use STLSlicer;
use STLSlicer::Openings;
use TestSTL qw(frame_tris box_tris write_stl run_cli);

my $T = tempdir(CLEANUP => 1);
# three 10 mm plates, 4 mm thick, with a 0.6, a 2 and a 4 mm square hole
write_stl("$T/f.stl", frame_tris(0, 0, 10, 10, 4.7, 4.7, 5.3, 5.3, 0, 4), frame_tris(20, 0, 30, 10, 24, 4, 26, 6, 0, 4),
          frame_tris(40, 0, 50, 10, 43, 3, 47, 7, 0, 4));
my $o = STLSlicer::Openings::find("$T/f.stl", undef, 0.8);
is(scalar @$o, 1, 'one opening under 0.8 mm');
is($o->[0]{axis}, 'z', '... along z');
cmp_ok(abs($o->[0]{d_mm} - 0.68), '<', 0.01, "... 0.6 mm square = $o->[0]{d_mm} mm round");
is_deeply([@{ $o->[0]{at} }[0, 1]], [5, 5], '... at its centre');
cmp_ok($o->[0]{length_mm}, '>=', 3.5, "... through the plate ($o->[0]{length_mm} mm)");
$o = STLSlicer::Openings::find("$T/f.stl", undef, 2.5);
is(scalar @$o, 2, 'two under 2.5 mm, the 4 mm hole is not listed');
$o = STLSlicer::Openings::find("$T/f.stl", [1, 0, 0, 0, 0, -1, 0, 1, 0], 0.8);
is($o->[0]{axis}, 'y', 'rotated 90 degrees about x: along y');
write_stl("$T/box.stl", box_tris(0, 0, 0, 10, 10, 10));
is(scalar @{ STLSlicer::Openings::find("$T/box.stl", undef, 3) }, 0, 'a solid box has none');
is(STLSlicer::Openings::find("$T/f.stl", undef, 0.8)->[0]{d_mm}, $o->[0]{d_mm}, 'same size either way');

my @l = STLSlicer::Openings::limit({});
is_deeply(\@l, [0.8, 0], 'uncalibrated limit 0.8');
@l = STLSlicer::Openings::limit({ hole_min_d_mm => 1.2 });
is_deeply(\@l, [1.2, 1], 'calibrated limit');
like(STLSlicer::Openings::risk('part 0', STLSlicer::Openings::find("$T/f.stl", undef, 2.5), 2.5, 1),
     qr/part 0: 2 opening\(s\) narrower than 2\.5 mm \(the smallest hole that stayed open on the calibration plate\).*0\.68 mm along z/, 'risk text');

# in a plan
mkdir "$T/slices";
my ($rc, $j) = run_cli('inspect', '--stl', "$T/f.stl", '--name', 'f', '--dir', "$T/slices");
($rc, $j) = run_cli('plan', '--job', $j->{job});
is($rc, 0, 'plan');
ok((grep { m/opening\(s\) narrower than 0\.8 mm \(not calibrated/ } @{ $j->{risks} }), 'the plan names the small opening') or diag explain $j->{risks};
done_testing;
