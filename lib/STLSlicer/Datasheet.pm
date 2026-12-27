package STLSlicer::Datasheet;
# M6: the values in one resin technical data sheet (TDS), for a new resin profile.
#
# The sheet is one the model found and fetched for this run (aicli: search, then
# fetch with output); the engine does no network. A PDF goes through pdftotext
# (a fixed argv, no shell); text works as well (aicli read_document's output).
# Every value comes with the line it was read from, so the model and the user can
# check it; nothing is guessed. extract() returns
#   { found => { key => { value, line } }, data => {...}, missing => [...] }
# where data is ready for `profiles --new ID --data` (the maker's ranges go under
# datasheet, which plans check exposures against).
use v5.36;
use utf8;
use Digest::SHA ();

our @KEYS = qw(name date wavelength_nm exposure_s bottom_exposure_s bottom_layers intensity_uw_cm2
               lift_mm bottom_lift_mm lift_speed_mm_min bottom_lift_speed_mm_min retract_speed_mm_min
               density_g_ml density_solid_g_ml viscosity_mpas_25c shrinkage_pct shore_d tensile_mpa
               elongation_pct flexural_strength_mpa flexural_modulus_mpa impact_j_m hdt_c post_cure);

sub _refuse ($reason, $options = undef) { die { reason => $reason, (defined $options ? (options => $options) : ()) } }

my $N = qr/(\d+(?:\.\d+)?)/;
my $TO = qr/\s*(?:-|~|–|—|to)\s*/;

# the text of a PDF through pdftotext -layout
sub pdf_text ($file) {
    _refuse("no file '$file'") unless -f $file;
    my $pid = open(my $fh, '-|', 'pdftotext', '-layout', '-enc', 'UTF-8', $file, '-');
    _refuse('pdftotext is not installed (poppler-utils); or give the text with --text FILE (aicli read_document can write it)',
            ['install poppler-utils', '--text FILE']) unless $pid;
    binmode $fh, ':encoding(UTF-8)';
    local $/; my $t = <$fh> // '';
    close $fh;
    _refuse("pdftotext could not read '$file' (not a PDF, or a scanned one with no text)", ['--text FILE']) if $? != 0 || $t !~ /\S/;
    return $t;
}

sub _lines ($text) {
    my @l;
    for my $raw (split /\r?\n|\f/, $text) {
        (my $s = $raw) =~ s/[\x{200b}\x{feff}]//g;              # zero-width marks some sheets carry
        $s =~ s/[：]/:/g; $s =~ s/[（]/(/g; $s =~ s/[）]/)/g; $s =~ s/、/. /g;
        $s =~ s/\s+/ /g; $s =~ s/^ //; $s =~ s/ $//;
        next if $s eq '' || $s =~ m/\A[A-Z]{1,2}\z/;            # watermark letters
        push @l, $s;
    }
    return @l;
}

sub _range ($s) {
    return [0 + $1, 0 + $2] if $s =~ m/$N$TO$N/;
    return [0 + $1, 0 + $1] if $s =~ m/$N/;
    return undef;
}
sub _num ($s) { $s =~ m/$N/ ? 0 + $1 : undef }

# rules in order: [key, line pattern, how to read the value from the rest of the line]
my @RULES = (
    [name => qr/^product name\s*:\s*(.+)$/i, sub ($m) { $m }],
    [date => qr/^date(?:\s*\/\s*revised)?\s*:\s*(.+)$/i, sub ($m) { $m }],
    [bottom_exposure_s => qr/bottom (?:layer )?exposure(?: time)?\s*:?\s*($N$TO$N|$N)\s*s/i, \&_range],
    [exposure_s => qr/(?<!bottom )(?:layer |normal )?exposure time\s*:?\s*($N$TO$N|$N)\s*s/i, \&_range],
    [bottom_layers => qr/bottom layers?(?: count| number)?\s*:?\s*($N$TO$N|$N)\b/i, \&_range],
    [intensity_uw_cm2 => qr/intensity(?: of)?\s*:?\s*($N$TO$N|$N)\s*[µμu]w/i, \&_range],
    [bottom_lift_mm => qr/bottom lift(?:ing)? distance\s*:?\s*($N$TO$N|$N)\s*mm/i, \&_range],
    [lift_mm => qr/(?<!bottom )lift(?:ing)? distance\s*:?\s*($N$TO$N|$N)\s*mm/i, \&_range],
    [bottom_lift_speed_mm_min => qr/bottom lift(?:ing)? speed\s*:?\s*($N$TO$N|$N)\s*mm\/min/i, \&_range],
    [lift_speed_mm_min => qr/(?<!bottom )lift(?:ing)? speed\s*:?\s*($N$TO$N|$N)\s*mm\/min/i, \&_range],
    [retract_speed_mm_min => qr/retract(?:ion)? speed\s*:?\s*($N$TO$N|$N)\s*mm\/min/i, \&_range],
    [wavelength_nm => qr/(?:wavelength\s*:?\s*|range of\s*)($N$TO$N|$N)\s*nm/i, \&_range],
    [wavelength_nm => qr/\b($N$TO$N)\s*nm\b/i, \&_range],
    [density_solid_g_ml => qr/(?:solid density|density \(solid[^)]*\)|cured density)\D*?($N$TO$N|$N)\s*g\s*\/\s*(?:cm|ml)/i, \&_range],
    [density_g_ml => qr/(?<!solid )density(?: \(liquid[^)]*\))?\D*?($N$TO$N|$N)\s*g\s*\/\s*(?:cm|ml)/i, \&_range],
    [viscosity_mpas_25c => qr/viscosity\D*?(?:25\s*°?\s*[℃C]\)?\D*?)?($N$TO$N|$N)(?!\s*°)/i, \&_range],
    [shrinkage_pct => qr/shrinkage\D*?($N$TO$N|$N)\s*%/i, \&_range],
    [shore_d => qr/shore\s*d[^0-9]*($N$TO$N|$N)/i, \&_range],
    [shore_d => qr/hardness\D*?($N$TO$N|$N)\s*D\b/i, \&_range],
    [tensile_mpa => qr/tensile strength\D*?(?:\d+\s+)?($N)\s*(?:±\s*\d+%?\s*)?(?:MPa)?/i, sub ($m) { _num($m) }],
    [elongation_pct => qr/elongation at break\D*?(?:\d+\s+)?($N)\s*(?:±\s*\d+\s*)?%/i, sub ($m) { _num($m) }],
    [flexural_strength_mpa => qr/(?:flexural|bending) strength\D*?(?:\d+\s+)?($N)/i, sub ($m) { _num($m) }],
    [flexural_modulus_mpa => qr/flexural modulus\D*?(?:\d+\s+)?($N)/i, sub ($m) { _num($m) }],
    [impact_j_m => qr/impact\D*?(?:\d+\s+)?($N)\s*(?:±\s*\d+%?\s*)?j\s*\/\s*m/i, sub ($m) { _num($m) }],
    [hdt_c => qr/heat deflection\D*?(?:0\.45\s*MPa\D*?)?(?:\d+\s+)?($N)\s*°?\s*[℃C]\b/i, sub ($m) { _num($m) }],
    [post_cure => qr/^.*post[- ]?cur(?:e|ing)\b.*$/i, sub ($m) { $m }],
);

# extract(text => T) -> { found, data, missing }
sub extract (%o) {
    my @lines = _lines($o{text} // '');
    my %found;
    for my $i (0 .. $#lines) {
        # matched without test-method codes (ASTM D2240, ISO 527) and temperature notes ((mPa.s, 25 ℃)), which
        # are numbers but not the value; the line shown is the sheet's own
        my $s = $lines[$i];
        $s =~ s/\b(?:ASTM|ISO|GB\/T)\s*[A-Z]?\s*\d+(?:[-.]\d+)*\b//g;
        1 while $s =~ s/\([^()]*\d\s*(?:℃|°\s*C)[^()]*\)//;      # innermost first: (NDJ-8S viscometer (25℃))
        $s =~ s/\s+/ /g;
        for my $r (@RULES) {
            my ($k, $re, $f) = @$r;
            next if $found{$k};
            next unless $s =~ $re;
            my $m = defined $1 ? $1 : $s;
            my $v = $f->($m);
            next unless defined $v && (!ref $v || @$v);
            $v =~ s/\s+$// unless ref $v;
            $found{$k} = { value => $v, line => $lines[$i], n => $i + 1 };
        }
    }
    # a title line when there is no "Product name:" (the line after TECHNICAL DATA SHEET)
    if (!$found{name}) {
        for my $i (0 .. $#lines - 1) {
            next unless $lines[$i] =~ m/technical data sheet/i;
            my $t = $lines[$i + 1];
            next unless $t =~ m/resin/i && length $t <= 100;
            $found{name} = { value => $t, line => $t, n => $i + 2 };
            last;
        }
    }
    # a date in the file name or URL (Elegoo: ... TDS 20240124.pdf) when the text has none
    if (!$found{date}) {
        for my $n (grep { defined } $o{url}, $o{file}) {
            (my $u = $n) =~ s/%20/ /g;
            next unless $u =~ m/(?<!\d)(20\d\d)(?:[-.]?)(0[1-9]|1[0-2])(?:[-.]?)(0[1-9]|[12]\d|3[01])(?!\d)/;
            $found{date} = { value => "$1-$2-$3", line => "(file name) $n", n => 0 };
            last;
        }
    }
    # data for profiles --new: only what was found, never a default
    my $v = sub ($k) { $found{$k} ? $found{$k}{value} : undef };
    my %ds;
    for (qw(exposure_s bottom_exposure_s)) { $ds{$_} = $v->($_) if ref $v->($_) }
    $ds{bottom_layers} = $v->('bottom_layers')->[0] if ref $v->('bottom_layers') && $v->('bottom_layers')->[0] == $v->('bottom_layers')->[1];
    for (qw(intensity_uw_cm2 wavelength_nm)) { $ds{$_} = $v->($_) if defined $v->($_) }
    for (qw(lift_mm bottom_lift_mm lift_speed_mm_min bottom_lift_speed_mm_min retract_speed_mm_min)) {   # one value, or the range given
        my $r = $v->($_) // next;
        $ds{$_} = $r->[0] == $r->[1] ? $r->[0] : $r;
    }
    $ds{post_cure} = $v->('post_cure') if defined $v->('post_cure');
    # the mechanical values (a number, or the range given): kept for stl-strength --resin
    for (qw(tensile_mpa elongation_pct flexural_modulus_mpa)) {
        my $x = $v->($_) // next;
        $ds{$_} = ref $x eq 'ARRAY' ? [sort { $a <=> $b } @$x] : $x;
    }
    my $src = join ', ', grep { defined && length } ($o{url} // $o{file}), (defined $v->('date') ? "dated " . $v->('date') : undef);
    $ds{source} = "TDS" . ($src ne '' ? ": $src" : '') if %ds;
    my %data;
    $data{name} = $v->('name') if defined $v->('name');
    $data{tds} = $o{url} // $o{file} if defined($o{url} // $o{file});
    if (ref(my $d = $v->('density_g_ml'))) { $data{density_g_ml} = 0 + sprintf('%.3f', ($d->[0] + $d->[1]) / 2) if $d->[0] >= 0.8 && $d->[1] <= 2.5 }
    for (qw(viscosity_mpas_25c density_solid_g_ml)) { $data{$_} = $v->($_) if ref $v->($_) }
    $data{volumetric_shrinkage_pct} = $v->('shrinkage_pct') if ref $v->('shrinkage_pct') && $found{shrinkage_pct}{line} =~ m/volum/i;
    $data{datasheet} = \%ds if %ds;
    my %mech = map { defined $v->($_) ? ($_ => $v->($_)) : () } qw(shore_d tensile_mpa elongation_pct flexural_strength_mpa flexural_modulus_mpa impact_j_m hdt_c);
    my @missing = grep { !$found{$_} } qw(name exposure_s bottom_exposure_s intensity_uw_cm2 wavelength_nm density_g_ml);
    return { found => \%found, data => \%data, mechanical => \%mech, missing => \@missing, lines => scalar @lines };
}

# from_file(pdf => F | text => F, url => U) -> the result for the CLI
sub from_file (%o) {
    my ($file, $text);
    if (defined $o{pdf}) { $file = $o{pdf}; $text = pdf_text($file) }
    elsif (defined $o{text}) {
        $file = $o{text};
        open my $fh, '<:encoding(UTF-8)', $file or _refuse("cannot read '$file': $!");
        local $/; $text = <$fh> // '';
    } else { _refuse('give --pdf FILE or --text FILE', ['--pdf FILE', '--text FILE']) }
    open my $fh, '<:raw', $file or _refuse("cannot read '$file': $!");
    my $sha = Digest::SHA->new(256)->addfile($fh)->hexdigest;
    (my $base = $file) =~ s{.*/}{};
    my $r = extract(text => $text, file => $base, url => $o{url});
    _refuse("no datasheet values found in '$file' (is it a TDS? a safety data sheet (SDS) has no print settings)", ['--pdf FILE', '--text FILE'])
        unless %{ $r->{found} };
    return { file => $file, sha256 => $sha, (defined $o{url} ? (url => $o{url}) : ()), %$r,
             next => @{ $r->{missing} }
                 ? 'check the values against the lines they came from; what is missing (' . join(', ', @{ $r->{missing} }) . ') may be on the product page or the bottle label; then profiles --new ID --data with data (add families.<printer>.layers with the exposures you choose)'
                 : 'check the values against the lines they came from, then profiles --new ID --data with data (add families.<printer>.layers with the exposures you choose)' };
}

1;
