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
# holes at an angle: the 0.6 mm hole of f.stl turned 30 deg about y, 45 deg about x, and toward a corner
sub rot ($ax, $deg) {
    my ($c, $s) = (cos($deg * 3.14159265358979 / 180), sin($deg * 3.14159265358979 / 180));
    return $ax eq 'x' ? [1, 0, 0, 0, $c, -$s, 0, $s, $c] : $ax eq 'y' ? [$c, 0, $s, 0, 1, 0, -$s, 0, $c] : [$c, -$s, 0, $s, $c, 0, 0, 0, 1];
}
sub mul ($a, $b) { [map { my ($i, $j) = (int($_ / 3), $_ % 3); $a->[3 * $i] * $b->[$j] + $a->[3 * $i + 1] * $b->[3 + $j] + $a->[3 * $i + 2] * $b->[6 + $j] } 0 .. 8] }
for my $case (['y 30', rot('y', 30)], ['x 45', rot('x', 45)], ['corner', mul(rot('z', 45), rot('y', 54.7356))]) {
    my ($name, $m) = @$case;
    my $want = [$m->[2], $m->[5], $m->[8]];                 # where the hole's z goes
    $o = STLSlicer::Openings::find("$T/f.stl", $m, 0.8);
    is(scalar @$o, 1, "$name: one opening, seen once") or diag explain $o;
    my $dot = abs($o->[0]{dir}[0] * $want->[0] + $o->[0]{dir}[1] * $want->[1] + $o->[0]{dir}[2] * $want->[2]);
    cmp_ok($dot, '>', cos(2 * 3.14159265358979 / 180), "$name: its direction within 2 deg (@{ $o->[0]{dir} })");
    cmp_ok(abs($o->[0]{d_mm} - 0.68), '<', 0.04, "$name: the same size across its axis ($o->[0]{d_mm} mm)");
    cmp_ok(abs($o->[0]{length_mm} - 4), '<', 0.7, "$name: about the plate's 4 mm long ($o->[0]{length_mm} mm)");
}
like(STLSlicer::Openings::risk('p', STLSlicer::Openings::find("$T/f.stl", rot('y', 30), 0.8), 0.8, 0), qr/0\.6\d mm along z, tilted 30 deg toward \+x/, 'the risk says how it leans');

done_testing;
