use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP ();
use lib 'lib', 't/lib';
use TestSTL qw(box_tris write_stl run_cli);
use STLSlicer::Profile;

my $tmp = tempdir(CLEANUP => 1);
local $ENV{STL2GOO_PROFILES} = $tmp;
my $prof = STLSlicer::Profile->new;
is($prof->dir, $tmp, 'new profiles go to the first dir');
ok((grep { $_ eq 'default' } $prof->list('resins')), 'built-in resins still listed');
ok($prof->path('resins', 'default'), 'built-in default found');

# a datasheet resin: exposure 2.2 s at 0.05 mm, a lower cantilever limit
my $data = { name => 'test resin', resin => 'Some ABS-like', density_g_ml => 1.08, price_per_l => 30,
             support_model => { cantilever_max_mm => 2.5 },
             families => { 'elegoo-saturn-4' => { layers => { '0.05' => { exposure_s => 2.2 } } } } };
my $r = eval { $prof->new_resin('test-abs', data => $data) } or diag explain $@;
ok($r, 'new resin written');
ok(-f "$tmp/resins/test-abs.json", 'file in the first dir');
is($r->{base}, 'default', 'derived from default');
like(join("\n", @{ $r->{warnings} }), qr/2\.2 s for 0\.05 mm .*datasheet/, 'datasheet exposure warned');
ok(!exists $r->{profile}{families}{'elegoo-saturn-4'}{layers}{'0.03'}, "the data's layer table replaces the base's (exposure belongs to the resin)");
ok(!exists $r->{profile}{unconfirmed}, 'base notes dropped');

my $prof2 = STLSlicer::Profile->new;
ok((grep { $_ eq 'test-abs' } $prof2->list('resins')), 'listed');
my $p = $prof2->params('elegoo-saturn-4', 'test-abs', 0.05);
is($p->{exposure_s}, 2.2, 'datasheet exposure used');
like($p->{exposure_source}, qr/\Adatasheet/, 'source marked datasheet');
is($p->{supports}{cantilever_mm}, 2.5, 'cantilever from the support model');
my $cp = eval { $prof2->new_resin('copy-abs', data => { name => 'copy' }) } or diag explain $@;
ok(!exists $cp->{profile}{datasheet}, "the base's datasheet is not inherited");
my $p0 = $prof2->params('elegoo-saturn-4', 'copy-abs', 0.03);
like($p0->{exposure_source}, qr/\Acopied from resin 'default' \(not printed with this resin\)/, "a base's printed exposure is not printed for the new resin");
is($prof2->params('elegoo-saturn-4', 'default', 0.03)->{supports}, undef, 'default: no calibrated cantilever');

# the resin maker's ranges (the SUNLU label): the printed default is inside them
my $dp = $prof2->params('elegoo-saturn-4', 'default', 0.03);
is_deeply($dp->{datasheet}{exposure_s}, [1.5, 4], 'label range in the params');
is_deeply([STLSlicer::Profile::datasheet_warnings($dp)], [], 'default inside the label ranges');
my @dw = STLSlicer::Profile::datasheet_warnings({ %$dp, exposure_s => 5, bottom_exposure_s => 70, bottom_layers => 6 });
is(scalar @dw, 3, 'three settings outside');
like($dw[0], qr/exposure 5 s is outside the resin maker's range 1\.5-4 s \(SUNLU ABS-Like bottle label/, 'names the range and source');
my $hot = eval { $prof2->new_resin('too-long', data => { datasheet => { source => 'test label', exposure_s => [1.5, 4] }, families => { 'elegoo-saturn-4' => { layers => { '0.05' => { exposure_s => 4.5 } } } } }) }
    or diag explain $@;
ok((grep { m/0\.05 mm: exposure 4\.5 s is outside/ } @{ $hot->{warnings} }), 'new resin warns outside the label');

sub refused ($code, $re, $name) {
    my $ok = eval { $code->(); 1 };
    my $e = $@;
    ok(!$ok && ref $e eq 'HASH' && $e->{reason} =~ $re, $name) or diag explain $e;
    return $e;
}
refused(sub { $prof2->new_resin('test-abs', data => $data) }, qr/exists.*replace/, 'existing id needs replace');
ok(eval { $prof2->new_resin('test-abs', data => { %$data, price_per_l => 31 }, replace => 1) }, 'replace works');
my $e = refused(sub { $prof2->new_resin('x2', data => { colour => 'red' }) }, qr/unknown resin key 'colour'/, 'unknown key');
ok((grep { $_ eq 'density_g_ml' } @{ $e->{options} }), 'options list the keys');
refused(sub { $prof2->new_resin('Bad Id', data => {}) }, qr/lower-case/, 'bad id');
refused(sub { $prof2->new_resin('x3', data => { density_g_ml => 9 }) }, qr/density/, 'density out of range');
refused(sub { $prof2->new_resin('x4', data => { families => { 'no-such' => { layers => {} } } }) }, qr/no printer profile/, 'unknown printer');
refused(sub { $prof2->new_resin('x5', data => { families => { 'elegoo-saturn-4' => { layers => { '0.05' => { exposure_s => 500 } } } } }) },
        qr/does not work for elegoo-saturn-4 at 0\.05/, 'exposure out of the printer limits');
refused(sub { $prof2->new_resin('x6', base => 'nope', data => {}) }, qr/no resins profile 'nope'/, 'unknown base');
ok(!-e "$tmp/resins/x5.json", 'refused profile not written');

# the CLI
my $out = `$^X bin/stl2goo profiles --new cli-resin --data '{"name":"cli","families":{"elegoo-saturn-4":{"layers":{"0.05":{"exposure_s":2.4}}}}}' 2>/dev/null`;
is($? >> 8, 0, 'cli exit 0');
my $j = JSON::PP->new->decode($out);
is($j->{id}, 'cli-resin', 'cli result');
$out = `$^X bin/stl2goo profiles --new cli-resin --data '{}' 2>/dev/null`;
is($? >> 8, 2, 'cli refusal exit 2');
like(JSON::PP->new->decode($out)->{error}{reason}, qr/exists/, 'cli refusal reason');
$out = `$^X bin/stl2goo profiles --resin cli-resin 2>/dev/null`;
is(JSON::PP->new->decode($out)->{name}, 'cli', 'cli shows the new resin');

# a job with the datasheet resin: the plan names the risk
write_stl("$tmp/cube.stl", box_tris(0, 0, 0, 10, 10, 10));
mkdir "$tmp/slices";
my ($rc, $ij) = run_cli('inspect', '--stl', "$tmp/cube.stl", '--name', 'c', '--dir', "$tmp/slices", '--resin', 'cli-resin', '--layer', '0.05');
is($rc, 0, 'inspect with the new resin') or diag explain $ij;
($rc, my $pj) = run_cli('plan', '--job', $ij->{job});
is($rc, 0, 'plan');
ok((grep { m/resin: the exposure 2\.40 s at 0\.05 mm is 'datasheet/ } @{ $pj->{risks} }), 'datasheet risk in the plan') or diag explain $pj->{risks};
($rc, $ij) = run_cli('inspect', '--stl', "$tmp/cube.stl", '--name', 'c2', '--dir', "$tmp/slices", '--resin', 'too-long', '--layer', '0.05');
($rc, $pj) = run_cli('plan', '--job', $ij->{job});
ok((grep { m/resin: exposure 4\.5 s is outside the resin maker's range/ } @{ $pj->{risks} }), 'label range risk in the plan') or diag explain $pj->{risks};

done_testing;
