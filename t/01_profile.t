use v5.36;
use Test::More;
use lib 'lib', 't/lib';
use STLSlicer::Profile;

my $p = STLSlicer::Profile->new;
is_deeply [$p->list('printers')], ['elegoo-saturn-4', 'elegoo-saturn-4-ultra'], 'printer profiles';
ok scalar(grep { $_ eq 'default' } $p->list('resins')), 'default resin present';

my $x = $p->params('elegoo-saturn-4', 'default', 0.03);
is $x->{res_x}, 11520, 'resolution x';
is $x->{res_y}, 5120, 'resolution y';
is $x->{mirror_y}, 1, 'Saturn 4 mirrors y';
is $x->{exposure_s}, 2.6, 'exposure from the whistle print';
is $x->{bottom_exposure_s}, 40, 'bottom exposure';
is $x->{bottom_layers}, 5, 'bottom layers';
is $x->{transition_layers}, 5, 'transition layers';
is $x->{normal}{lift_speed}, 60, 'two-stage motion read';
is $x->{normal}{retract2_mm}, 3, 'retract2 distance';

my $e = eval { $p->params('elegoo-saturn-4', 'default', 0.05); 1 } ? undef : $@;
like $e->{reason}, qr/no calibrated exposure for 0.05/, 'uncalibrated layer height refused';
is_deeply $e->{options}, [0.03], 'refusal lists the calibrated heights';

$e = eval { $p->params('elegoo-saturn-4', 'nope'); 1 } ? undef : $@;
like $e->{reason}, qr/no resins profile 'nope'/, 'unknown resin refused';
ok grep({ $_ eq 'default' } @{$e->{options}}), 'refusal lists resins';

$e = eval { $p->params('elegoo-saturn-4-ultra', 'default'); 1 } ? undef : $@;
like $e->{reason}, qr/no settings for printer/, 'resin without that printer family refused';

$e = eval { $p->params('../etc', 'default'); 1 } ? undef : $@;
like $e->{reason}, qr/lower-case word/, 'path-like profile id refused';

done_testing;
