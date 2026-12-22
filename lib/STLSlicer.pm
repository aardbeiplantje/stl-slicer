package STLSlicer;
use v5.36;
our $VERSION = '0.1.0';
require XSLoader;
XSLoader::load('STLSlicer', $VERSION);

# slice_goo($stl, $goo, \%params, \%place) -> \%stats
#   params: engine parameters (see STLSlicer::Profile::params)
#   place:  at_x, at_y (mm, model bbox centre on the plate; default plate centre),
#           z_mm (model z min above the plate, default 0), rotation (9 numbers, row-major)
sub slice_goo ($stl, $goo, $params, $place = {}) {
    return _slice_goo($stl, $goo, $params, $place);
}

# supports only (tests and tools): _prepare with opts { supports => \%so }
sub _supports ($stl, $rot, $so, $oo, $out) {
    return _prepare($stl, $rot, { supports => $so }, $oo, $out);
}

1;
__END__

=head1 NAME

STLSlicer - STL to GOO slicer engine (XS binding to libstlslice)

=head1 SYNOPSIS

  use STLSlicer;
  use STLSlicer::Profile;
  my $p = STLSlicer::Profile->new->params('elegoo-saturn-4', 'default', 0.03);
  my $st = STLSlicer::slice_goo('model.stl', 'model.goo', $p);

=cut
