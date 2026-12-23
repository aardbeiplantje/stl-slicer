use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use Digest::SHA ();
use lib 'blib/lib', 'blib/arch', 'lib', 't/lib';
use STLSlicer;
use STLSlicer::Profile;
use TestSTL qw(box_tris write_stl);

# the .goo does not depend on the number of rasterizer threads
my $T = tempdir(CLEANUP => 1);
write_stl("$T/a.stl", box_tris(0, 0, 0, 20, 20, 10.1), box_tris(4, 4, 3, 16, 16, 8, 1));   # a closed void
write_stl("$T/b.stl", box_tris(0, 0, 0, 3, 3, 5));
my $p = STLSlicer::Profile->new(dir => 'profiles')->params('elegoo-saturn-4', 'default', 0.03);
$p->{created} = '2026-12-23T00:00:00Z';
my @parts = ({ stl => "$T/a.stl", place => { at_x => 60, at_y => 50 }, cuts => [[10, -1, 5, 10, 21, 5, 1.5]] },
             { stl => "$T/b.stl", place => { at_x => 120, at_y => 70 } });
my (%sha, %vol);
for my $t (1, 2, 3, 5, 16) {
    my $st = STLSlicer::_slice_parts("$T/t$t.goo", { %$p, threads => $t }, \@parts);
    open my $fh, '<:raw', "$T/t$t.goo" or die; my $d = Digest::SHA->new(256); $d->addfile($fh);
    $sha{$t} = $d->hexdigest; $vol{$t} = $st->{volume_mm3};
    is($st->{layers}, 337, "$t thread(s): 337 layers");
}
is(scalar(keys %{{ reverse %sha }}), 1, 'the same bytes for 1, 2, 3, 5 and 16 threads');
is(scalar(keys %{{ reverse %vol }}), 1, 'the same volume');
is(STLSlicer::Profile::_threads(), 4, 'default 4 threads') unless defined $ENV{STL2GOO_THREADS};
{ local $ENV{STL2GOO_THREADS} = 'x'; is(STLSlicer::Profile::_threads(), 4, 'bad value: default') }
{ local $ENV{STL2GOO_THREADS} = 200; is(STLSlicer::Profile::_threads(), 64, 'capped at 64') }
done_testing;
