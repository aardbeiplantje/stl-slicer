use v5.36;
use utf8;
use Test::More;
use File::Temp qw(tempdir);
use JSON::PP ();
use lib 'blib/lib', 'blib/arch', 'lib', 't/lib';
use STLSlicer::Datasheet;
use TestSTL qw(run_cli);

# datasheet (M6): the values of one resin TDS, each with the line it came from.
# The sheets here are made up, in the two layouts seen so far (labelled lines;
# a property table with test-method codes), so no maker's text is in the repo.
my $tmp = tempdir(CLEANUP => 1);
sub spit ($f, $t) { open my $h, '>:encoding(UTF-8)', $f or die; print $h $t; close $h }

my $a = <<'TDS';
                    EL
       Technical Data Sheet
       Product name：Test ABS-Like 9 Photopolymer Resin
                                     OO
       Viscosity: 150-210mPa s (rotational viscometer (25℃))
       Density: 1.05-1.25g/cm³ (density meter (25℃))
       Recommended printing time: Bottom exposure time 25-35s, layer exposure time 2.5-3.5s.
       (based on the printer with intensity of 3500-4500µw/㎝²)
       Bottom Lift Distance: 6mm
       Lifting Distance: 5mm
       Bottom Lift Speed: 60mm/min
       Lifting Speed: 80mm/min
       Retract Speed: 150mm/min
       Wavelength: 385~410nm
       ④Post curing condition: 405nm UV for one minute.
       2、Tensile strength(MPa): 40±10%
       5、Elongation at break(%): 24±10%
       8、Hardness(Shore D)：80-88
TDS
my $r = STLSlicer::Datasheet::extract(text => $a, file => 'Test ABS TDS 20240124.pdf');
my $f = $r->{found};
is $f->{name}{value}, 'Test ABS-Like 9 Photopolymer Resin', 'labelled: the name (full-width colon)';
is_deeply $f->{exposure_s}{value}, [2.5, 3.5], '... the layer exposure range';
is_deeply $f->{bottom_exposure_s}{value}, [25, 35], '... the bottom exposure range, from the same line';
like $f->{exposure_s}{line}, qr/layer exposure time 2\.5-3\.5s/, '... with the line it came from';
is_deeply $f->{intensity_uw_cm2}{value}, [3500, 4500], '... the light intensity it assumes';
is_deeply $f->{wavelength_nm}{value}, [385, 410], '... the wavelength (385~410)';
is_deeply $f->{viscosity_mpas_25c}{value}, [150, 210], '... the viscosity, not the 25 degC of the note';
is_deeply $f->{lift_mm}{value}, [5, 5], '... the lift, not the bottom lift';
is_deeply $f->{bottom_lift_mm}{value}, [6, 6], '... the bottom lift';
is $f->{tensile_mpa}{value}, 40, '... the tensile strength, not the item number';
is_deeply $f->{shore_d}{value}, [80, 88], '... Shore D';
is $f->{date}{value}, '2024-01-24', '... the date from the file name';
is_deeply $r->{missing}, [], '... nothing missing';
my $d = $r->{data};
is $d->{density_g_ml}, 1.15, 'data: density, the middle of the range';
is_deeply $d->{datasheet}{exposure_s}, [2.5, 3.5], '... the exposure range under datasheet (plans check against it)';
is $d->{datasheet}{lift_mm}, 5, '... one value as a number';
like $d->{datasheet}{source}, qr/\ATDS: Test ABS TDS 20240124\.pdf, dated 2024-01-24\z/, '... the source';

my $b = <<'TDS';
Date / Revised: 3.10.2025​
                                 TECHNICAL DATA SHEET
                              Testlogic Tough Grey Resin
Good compatibility with most DLP, SLA, and LCD 3D printers in the range of 385-405 nm.
Property                                    Method       Metric
Density (liquid resin)                    ASTM D4052   1.17 g/cm3
Solid Density                             ASTM D792    1.26 g/cm3
Viscosity (mPa.s, 25 ℃)                   ASTM D7867   300 - 600
Shore D Hardness                          ISO868          80D
Mold Shrinkage (23°C)                     ISO294          3%
Tensile Strength                           ISO 527      28 MPa
Elongation at Break                        ISO 527        25%
Heat Deflection Temperature at 0.45 MPa     ISO 75       50 °C
TDS
$r = STLSlicer::Datasheet::extract(text => $b);
$f = $r->{found};
is $f->{name}{value}, 'Testlogic Tough Grey Resin', 'table: the name from the title line';
is $f->{date}{value}, '3.10.2025', '... the revision date';
is_deeply $f->{density_g_ml}{value}, [1.17, 1.17], '... the liquid density, not the method code';
is_deeply $f->{density_solid_g_ml}{value}, [1.26, 1.26], '... the solid density';
is_deeply $f->{viscosity_mpas_25c}{value}, [300, 600], '... the viscosity past the header and the method';
is_deeply $f->{shore_d}{value}, [80, 80], '... Shore D 80, not ISO868';
is $f->{tensile_mpa}{value}, 28, '... tensile 28 MPa, not ISO 527';
is $f->{hdt_c}{value}, 50, '... HDT 50 degC';
is_deeply $f->{wavelength_nm}{value}, [385, 405], '... the wavelength from the text';
is_deeply $r->{missing}, [qw(exposure_s bottom_exposure_s intensity_uw_cm2)], '... the print settings are missing (not on this sheet)';
ok !exists $r->{data}{volumetric_shrinkage_pct}, '... mold shrinkage is not taken as volumetric';
ok !exists $r->{data}{datasheet}{exposure_s}, '... and no exposure is made up';

# the CLI: text in, values and data out; refusals with options
spit("$tmp/a.txt", $a);
my ($rc, $j) = run_cli('datasheet', '--text', "$tmp/a.txt", '--url', 'https://example.com/tds/Test%20ABS%20TDS%2020240124.pdf');
is $rc, 0, 'cli: read' or diag explain $j;
is $j->{data}{tds}, 'https://example.com/tds/Test%20ABS%20TDS%2020240124.pdf', '... the url kept as the source';
is $j->{found}{date}{value}, '2024-01-24', '... the date from the url';
like $j->{sha256}, qr/\A[0-9a-f]{64}\z/, '... the file hash';
like $j->{found}{viscosity_mpas_25c}{line}, qr/25℃/, '... lines kept as UTF-8';
($rc, $j) = run_cli('datasheet');
is $rc, 2, 'no file: refused';
is_deeply $j->{error}{options}, ['--pdf FILE', '--text FILE'], '... with the options';
spit("$tmp/sds.txt", "Safety Data Sheet\nSection 1: identification\n");
($rc, $j) = run_cli('datasheet', '--text', "$tmp/sds.txt");
is $rc, 2, 'a sheet with no values: refused';
like $j->{error}{reason}, qr/no datasheet values/, '... it says so';
($rc, $j) = run_cli('datasheet', '--text', "$tmp/a.txt", '--url', 'file:///etc/passwd');
is $rc, 2, 'a url that is not http(s): refused';

# the data goes straight into a new profile (with an exposure the model chose)
local $ENV{STL2GOO_PROFILES} = "$tmp/prof";
($rc, $j) = run_cli('datasheet', '--text', "$tmp/a.txt");
my $data = $j->{data};
$data->{families} = { 'elegoo-saturn-4' => { layers => { '0.05' => { exposure_s => 3.0 } } } };
spit("$tmp/data.json", JSON::PP->new->canonical->encode($data));
($rc, $j) = run_cli('profiles', '--new', 'test-abs-9', '--data-file', "$tmp/data.json");
is $rc, 0, 'profiles --new takes the data' or diag explain $j;
ok scalar(grep { /bottom exposure 40 s is outside the resin maker's range 25-35 s/ } @{ $j->{warnings} }), '... and checks the base bottom exposure against the sheet';

done_testing;
