use v5.36;
use Test::More;
use lib 'blib/lib', 'blib/arch', 'lib', 't/lib';
use STLSlicer::Orient;
use STLSlicer::Job;
use STLSlicer::Profile;
use STLSlicer::Report;

# cosmetic sides: how they lean in each orientation, the ranking that keeps layer steps off them, and the
# thinner layer the resin offers when they lean anyway
$ENV{STL2GOO_PROFILES} = 'profiles';
my $r2 = sqrt(0.5);
my %cand = (
    up   => { id => 'up',   label => 'as given', down => [0, 0, -1],        score => 100, printable_now => 1, flags => {} },
    t45  => { id => 't45',  label => 'tilted',   down => [0, -$r2, -$r2],   score => 101, printable_now => 1, flags => {} },
    side => { id => 'side', label => 'on side',  down => [0, -1, 0],        score => 110, printable_now => 1, flags => {} },
    t30  => { id => 't30',  label => 'tilted 30', down => [0, -0.5, -sqrt(0.75)], score => 120, printable_now => 1, flags => {} },
);
is_deeply STLSlicer::Orient::cosmetic_tilts($cand{up}, ['+z', '+x', '-z']), { '+z' => 0, '+x' => 90, '-z' => 180 }, 'tilts: up, a wall, down';
is_deeply STLSlicer::Orient::cosmetic_tilts($cand{t45}, ['+z', [0, 1, 0]]), { '+z' => 45, '[0,1,0]' => 45 }, '... 45 deg, a side given as a vector';

my $d = sub (@s) { STLSlicer::Orient::cosmetic_dirs([@s]) };
my $W = $STLSlicer::Orient::COSMETIC_W;
is STLSlicer::Orient::cosmetic_cost($cand{up}, $d->('+z')), 0, 'cost: facing up is free';
is sprintf('%.6f', STLSlicer::Orient::cosmetic_cost($cand{up}, $d->('+x'))), sprintf('%.6f', 0), '... so is a vertical wall';
is sprintf('%.3f', STLSlicer::Orient::cosmetic_cost($cand{t45}, $d->('+z'))), sprintf('%.3f', $W), '... 45 deg costs the most of the upward ones';
cmp_ok STLSlicer::Orient::cosmetic_cost($cand{t30}, $d->('+z')), '<', $W, '... 30 deg less';
cmp_ok STLSlicer::Orient::cosmetic_cost({ down => [0, -$r2, $r2] }, $d->('+z')), '>', $W, '... leaning down more';

# ranking: score plus cost; without cosmetic sides only the score counts
my $an = { stl => 'x.stl', candidates => [@cand{qw(up t45 side t30)}] };
is STLSlicer::Orient::pick($an, 'auto')->{id}, 'up', 'no cosmetic sides: best score';
is STLSlicer::Orient::pick($an, 'auto', cosmetic => ['+z'])->{id}, 'up', '+z cosmetic: up keeps it flat';
is STLSlicer::Orient::pick($an, 'auto', cosmetic => ['+y'])->{id}, 'up', '+y cosmetic: a wall in "up"';
my $an2 = { stl => 'x.stl', candidates => [@cand{qw(t45 side t30)}] };
is STLSlicer::Orient::pick($an2, 'auto')->{id}, 't45', 'without "up": the 45 deg tilt has the best score';
is STLSlicer::Orient::pick($an2, 'auto', cosmetic => ['+z'])->{id}, 'side', '... but with +z cosmetic, lying on a side keeps it a wall';
my @scores = map { $_->{score} } @{ $an->{candidates} };
is_deeply \@scores, [100, 101, 110, 120], '... candidates are not changed';

# thinner layer: only when a cosmetic side leans and the resin has a thinner calibrated layer
my $prof = STLSlicer::Profile->new;
my $p05 = $prof->params('elegoo-saturn-4', 'inslogic-nylon-tough-grey', 0.05);
my $job = { printer => 'elegoo-saturn-4', resin => 'inslogic-nylon-tough-grey', layer_mm => 0.05 };
my $a = STLSlicer::Job::layer_advice($job, $p05, [{ cosmetic_tilt => { '+z' => 45, '+x' => 90 } }], 6);
is $a->{layer_mm}, 0.03, 'leaning side, 0.03 available: advised';
is_deeply $a->{sides}, ['+z'], '... for the side that leans';
cmp_ok $a->{hours}, '>', 6 * 0.05 / 0.03 * 0.8, "... with its time ($a->{hours} h)";
ok !STLSlicer::Job::layer_advice($job, $p05, [{ cosmetic_tilt => { '+z' => 0, '+x' => 90 } }], 6), 'nothing leans: no advice';
my $p03 = $prof->params('elegoo-saturn-4', 'inslogic-nylon-tough-grey', 0.03);
ok !STLSlicer::Job::layer_advice({ %$job, layer_mm => 0.03 }, $p03, [{ cosmetic_tilt => { '+z' => 45 } }], 6), 'already the thinnest: no advice';

# the words for the side that faces the plate
is STLSlicer::Report::side_name([0, 0, 1]), '+z side', 'straight: the side';
is STLSlicer::Report::side_name([0.999, 0.04, 0]), '+x side, tipped 2&deg; toward +y', 'a slight tip names the axis it leans to';
like STLSlicer::Report::side_name([$r2, $r2, 0]), qr/edge between its \+x and \+y sides/, 'half way: the edge';

done_testing;
