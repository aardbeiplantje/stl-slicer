use v5.36;
use ExtUtils::MakeMaker;

# The C engine is built as a static library with its own strict flags
# (C99, no FMA contraction for bit-identical output on x86_64 and aarch64);
# the XS glue is compiled with Perl's own flags and linked against it.
my $CFLAGS = '-O2 -std=c99 -D_DEFAULT_SOURCE -fPIC -pthread -ffp-contract=off -Wall -Wextra -Werror';
my @SRC = qw(mesh raster goo preview orient support hollow openings walls check strength voxel strength_mesh);

WriteMakefile(
    NAME          => 'STLSlicer',
    VERSION_FROM  => 'lib/STLSlicer.pm',
    ABSTRACT      => 'STL to GOO slicer for resin printers',
    LICENSE       => 'mit',
    MIN_PERL_VERSION => '5.036',
    EXE_FILES     => ['bin/stl2goo', 'bin/stl-strength'],
    INC           => '-Isrc',
    LIBS          => ['-lm -lpthread'],
    MYEXTLIB      => 'src/libstlslice$(LIB_EXT)',
    PREREQ_PM     => {},
    TEST_REQUIRES => { 'Test::More' => 0 },
    clean         => { FILES => 'src/*.o src/libstlslice$(LIB_EXT) tools/goo-compare t/tmp' },
    test          => { TESTS => 't/*.t' },
    depend        => { '$(OBJECT)' => 'src/stlslice.h src/strength.h' },   # the XS glue sees the engine's structs
);

sub MY::postamble {
    my $objs = join ' ', map { "src/$_.o" } @SRC;
    my $rules = join '', map { "src/$_.o: src/$_.c src/stlslice.h src/internal.h\n\t\$(CC) $CFLAGS -c src/$_.c -o src/$_.o\n\n" } @SRC;
    return <<"MAKE";
$rules
\$(MYEXTLIB): $objs
\t\$(AR) cr \$(MYEXTLIB) $objs
\t\$(RANLIB) \$(MYEXTLIB)

tools/goo-compare: tools/goo-compare.c \$(MYEXTLIB)
\t\$(CC) $CFLAGS -o tools/goo-compare tools/goo-compare.c \$(MYEXTLIB) -lm

tools: tools/goo-compare

pure_all :: tools
MAKE
}
