use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP ();
use lib 'blib/lib', 'blib/arch', 'lib', 't/lib';
use TestSTL qw(box_tris sphere_tris write_stl run_cli read_stl_tris);
use STLSlicer;
use STLSlicer::Mesh;

# the mesh check (PLAN.md §5.1): what prints wrong is repaired, what is harmless is counted, big gaps are reported
my $T = tempdir(CLEANUP => 1);
my $J = JSON::PP->new->canonical;
sub slurp ($f) { open my $h, '<:raw', $f or die "$f: $!"; local $/; <$h> }
sub rev (@t) { map { [reverse @$_] } @t }
my $n = 0;
sub chk ($tris, %o) { my $f = "$T/m" . $n++ . '.stl'; write_stl($f, @$tris); (STLSlicer::_mesh_check($f, { %o }, "$f.out"), "$f.out") }

my @b = box_tris(0, 0, 0, 10, 10, 10);
my ($c) = chk(\@b);
is_deeply([@$c{qw(shells open_edges nonmanifold_edges faces_flipped shells_flipped changed)}], [1, 0, 0, 0, 0, 0], 'a closed box: nothing to do');
is($c->{volume_mm3}, 1000, '... 1000 mm3');
($c, my $out) = chk([@b[0 .. 3], rev(@b[4, 5]), @b[6 .. 11]]);
is($c->{faces_flipped}, 2, 'two faces the wrong way: turned');
ok($c->{changed} && -s $out, '... and the repaired mesh is written');
is(STLSlicer::mesh_info($out)->{volume_mm3}, 1000, '... closed and facing out');
($c) = chk([rev(@b)]);
is_deeply([@$c{qw(shells_flipped faces_flipped)}], [1, 0], 'an inside-out box is turned around as a whole');
($c) = chk([box_tris(0, 0, 0, 30, 30, 30), box_tris(5, 5, 5, 25, 25, 25, 1)]);
is_deeply([@$c{qw(cavities shells_flipped changed)}], [1, 0, 0], 'a box with an inner cavity (facing in) is right as it is');
($c) = chk([rev(box_tris(0, 0, 0, 30, 30, 30), box_tris(5, 5, 5, 25, 25, 25, 1))]);
is_deeply([@$c{qw(cavities shells_flipped)}], [1, 2], 'the same all inside-out: both turn, the cavity stays a cavity');
is($c->{volume_mm3}, 19000, '... 27000 - 8000 mm3');
($c) = chk([box_tris(0, 0, 0, 30, 30, 30), box_tris(5, 5, 5, 25, 25, 25)]);
is_deeply([@$c{qw(nested shells_flipped changed)}], [1, 0, 0], 'a solid inside a solid, both facing out: left (it prints solid)');
($c) = chk([box_tris(0, 0, 0, 10, 10, 10), rev(box_tris(5, 5, 5, 15, 15, 15))]);
is($c->{shells_flipped}, 1, 'an inside-out box overlapping another: turned (else the overlap would print empty)');
is($c->{volume_mm3}, 2000, '... both count');
($c) = chk([@b, @b[0, 1], [reverse @{ $b[3] }]]);
is_deeply([@$c{qw(duplicate pairs_kept open_edges changed)}], [3, 1, 0, 1], 'doubled faces, one facing the other way on the surface: one copy stays, the box stays closed');
ok($c->{changed}, '... a change: the two copies together would cancel and leave a hole');
($c) = chk([@b, [[0, 0, 0], [0, 0, 0], [1, 1, 1]]]);
is_deeply([@$c{qw(degenerate changed)}], [1, 0], 'a degenerate triangle is dropped; that alone changes nothing printed');
($c) = chk([@b[0 .. 10]]);
is_deeply([@$c{qw(open_edges loops loops_closed)}], [3, 1, 0], 'a missing face triangle: a 34 mm gap, reported, not closed');
cmp_ok(abs($c->{largest_open_mm} - (20 + sqrt(200))), '<', 1e-6, "... its perimeter ($c->{largest_open_mm} mm)");

# a small gap: a ball of 1.5 mm without its top cap (32 edges, 1.8 mm around) is closed with a fan
my @ball = sphere_tris(0, 0, 0, 1.5, 32, 16);
($c, $out) = chk([@ball[32 .. $#ball]]);
is_deeply([@$c{qw(loops loops_closed open_edges)}], [1, 1, 32], 'a ball without its top cap: the gap is closed');
my $full = STLSlicer::mesh_info(do { write_stl("$T/ball.stl", @ball); "$T/ball.stl" })->{volume_mm3};
cmp_ok(abs($c->{volume_mm3} - $full) / $full, '<', 0.01, "... the volume is back ($c->{volume_mm3} vs $full mm3)");
my ($c2) = STLSlicer::_mesh_check($out, {}, undef);
is_deeply([@$c2{qw(open_edges changed)}], [0, 0], '... and the result checks clean');
($c) = chk([@ball[32 .. $#ball]], close_mm => 1);
is($c->{loops_closed}, 0, 'with a 1 mm limit it stays open');

# scale and determinism
($c) = chk(\@b, scale => 25.4);
cmp_ok(abs($c->{volume_mm3} - 1000 * 25.4 ** 3), '<', 1e-3 * 25.4 ** 3, 'scale 25.4: an inch box');
ok($c->{changed}, '... which is a change');
my (undef, $o1) = chk([rev(@b)]); my (undef, $o2) = chk([rev(@b)]);
is(slurp($o1), slurp($o2), 'the same repair, the same bytes');

# the module: wording, units
my $m = STLSlicer::Mesh::check("$T/m1.stl");
like($m->{repaired}[0], qr/2 face\(s\) turned/, 'the repair in words');
my $u = STLSlicer::Mesh::units_hint([2, 1, 0.5], { size_x => 218.88, size_y => 122.88, size_z => 220 });
is_deeply([map { $_->{scale} } @{ $u->{options} }], [25.4, 10, 1000], 'a 2 mm part: inches, cm or m?');
ok($u->{options}[0]{fits} && !$u->{options}[2]{fits}, '... inches fit the plate, metres do not');
ok(!STLSlicer::Mesh::units_hint([20, 10, 5], {}), 'a 20 mm part: no hint');
my $e = eval { STLSlicer::Mesh::check("$T/m1.stl", scale => 0) } ? undef : $@;
like($e->{reason} // '', qr/scale must be a number from 0\.001 to 1000/, 'scale 0 is refused');

# inspect: the repaired copy is used, the source recorded, the report says so; a gap is a plan risk
mkdir "$T/slices";
write_stl("$T/flipped.stl", @b[0 .. 3], rev(@b[4, 5]), @b[6 .. 11]);
my ($rc, $in) = run_cli('inspect', '--stl', "$T/flipped.stl", '--dir', "$T/slices", '--name', 'flip', '--created', '2026-12-25T00:00:00Z');
is($rc, 0, 'inspect a box with 2 faces flipped') or diag explain $in;
my $job = $J->decode(slurp("$in->{job}/job.json"));
like($job->{parts}[0]{stl}, qr{/flip/part0\.stl\z}, 'the job uses the repaired copy');
like($job->{parts}[0]{source}{stl}, qr{/flipped\.stl\z}, '... and records the source');
is_deeply($in->{parts}[0]{mesh}{repaired}, ['2 face(s) turned to agree with the rest of their shell'], 'inspect shows the repair');
($rc, my $pl) = run_cli('plan', '--job', $in->{job}, '--choices', '{}');
is($rc, 0, 'plan') or diag explain $pl;
like(slurp("$in->{job}/report.html"), qr/The file was repaired before slicing: 2 face\(s\) turned/, 'the report says it was repaired');

write_stl("$T/gap.stl", @b[0 .. 10]);
($rc, $in) = run_cli('inspect', '--stl', "$T/gap.stl", '--dir', "$T/slices", '--name', 'gap', '--created', '2026-12-25T00:00:00Z');
$job = $J->decode(slurp("$in->{job}/job.json"));
like($job->{parts}[0]{stl}, qr{/gap\.stl\z}, 'a gap it cannot close: the file is used as given');
($rc, $pl) = run_cli('plan', '--job', $in->{job}, '--choices', '{}');
my $plan = $J->decode(slurp("$in->{job}/plan.json"));
ok((grep { m/part 0: mesh: 1 gap\(s\) in the surface left open \(34\.1 mm/ } @{ $plan->{verify}{risks} }), 'the plan lists the gap as a risk') or diag explain $plan->{verify}{risks};

write_stl("$T/tiny.stl", box_tris(0, 0, 0, 2, 1, 0.5));
($rc, $in) = run_cli('inspect', '--stl', "$T/tiny.stl", '--dir', "$T/slices", '--name', 'tiny', '--created', '2026-12-25T00:00:00Z');
is_deeply([map { $_->{scale} } @{ $in->{parts}[0]{mesh}{units}{options} }], [25.4, 10, 1000], 'a 2 mm part: inspect asks about units');
($rc, $in) = run_cli('inspect', '--stl', "$T/tiny.stl", '--scale', '25.4', '--dir', "$T/slices", '--name', 'tiny', '--created', '2026-12-25T00:00:00Z');
is($rc, 0, 'inspect again with --scale 25.4');
is_deeply($in->{parts}[0]{size_mm}, [50.8, 25.4, 12.7], '... the part is 2 x 1 x 0.5 inches');
ok(!$in->{parts}[0]{mesh}{units}, '... and no more units hint');
($rc, my $bad) = run_cli('inspect', '--stl', "$T/tiny.stl", '--scale', 'abc', '--dir', "$T/slices", '--name', 'tiny2');
is($rc, 2, 'a bad scale is refused');
like($bad->{error}{reason}, qr/scale must be a number/, '... with the reason');
# limits: a scale that takes the part past +-100 m is refused with the scale named; an empty result is fine
my $se = eval { STLSlicer::_mesh_check("$T/m0.stl", { scale => 20000 }, undef); 1 } ? '' : $@;
like($se, qr/scaled by 20000 the part reaches 200000 mm/, 'a scale past the coordinate limit is refused, naming the scale');
($c) = chk([[[0, 0, 0], [0, 0, 0], [1, 1, 1]]]);
is_deeply([@$c{qw(tris_out degenerate changed)}], [0, 1, 0], 'only a degenerate triangle: an empty result, no error');

# coordinates that are not finite or beyond +-100 m are refused at load (found by tools/fuzz.sh)
for my $v (['nan', 9**9**9 / 9**9**9, qr/not a number/], ['inf', 9**9**9, qr/infinite/], ['1e30', 1e30, qr/too large/]) {
    my $f = "$T/bad_$v->[0].stl";
    open my $h, '>:raw', $f or die; print $h "\0" x 80, pack('V', 1), pack('f<3', 0, 0, 1), pack('f<9', 0, 0, 0, 1, 0, 0, 0, 1, $v->[1]), "\0\0"; close $h;
    my $err = eval { STLSlicer::mesh_info($f); 1 } ? '' : $@;
    like($err, qr/triangle 0 has a coordinate that is/, "a coordinate of $v->[0] is refused");
    like($err, $v->[2], '... saying why');
}
done_testing;
