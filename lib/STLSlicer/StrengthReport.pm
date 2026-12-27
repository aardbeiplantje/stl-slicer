package STLSlicer::StrengthReport;
# report.html for stl-strength (PLAN M12): one self-contained page. The three sheets are inlined as PNG
# data URIs; no scripts and no external requests. Built only from the result hash (and the input
# description): every number comes from the engine, the notes are the model's reading of the request,
# shown as such and HTML-escaped. Deterministic: the same input gives the same bytes (no time, no paths).
use v5.36;
use STLSlicer::Report ();

sub esc ($s) { STLSlicer::Report::esc($s) }

our $EXTRA_CSS = <<'CSS';
.unknown{border-color:#7a8696;background:#f4f5f7} .pic{margin:8px 0} .pic img{display:block;width:100%;max-width:980px;height:auto;border:1px solid #d5dbe1;border-radius:6px;background:#000}
.caps{display:grid;grid-template-columns:repeat(3,1fr);gap:2px 8px;font-size:12px;color:#5b6b7b;margin:4px 0 12px;max-width:640px}
.bar{height:16px;background:linear-gradient(to right,#0000ff,#00ff00,#ff0000);border-radius:4px;margin:10px 0 2px;max-width:640px}
.barlab{display:flex;justify-content:space-between;font-size:13px;max-width:640px;color:#1d2b3a}
.legend{font-size:13px;color:#5b6b7b}
CSS

# a WHERE (a side or box:...) in words: "at the bottom (-z)", "on the +x side (+x)", "in the box x 0 to 10, ... mm"
sub where_words ($w) {
    if ($w =~ m/\Abox:([^,]*),([^,]*),([^,]*),([^,]*),([^,]*),([^,]*)\z/) {
        return "in the box x $1 to $4, y $2 to $5, z $3 to $6 mm";
    }
    my %top = ('-z' => 'at the bottom (-z)', '+z' => 'on the top (+z)');
    return $top{$w} // "on the $w side ($w)";
}

# a --load WHERE=FX,FY,FZ in words: "10 N toward +x on the top (+z)"; each force component spelled out
sub load_words ($l) {
    my ($w, $f) = $l =~ m/\A(.*)=([^=]*)\z/ or return $l;
    my @c = split /,/, $f;
    my @parts;
    for my $k (0 .. 2) {
        my $v = 0 + $c[$k];
        next if $v == 0;
        push @parts, sprintf('%g N toward %s%s', abs($v), $v > 0 ? '+' : '-', (qw(x y z))[$k]);
    }
    return join(' and ', @parts) . ' ' . where_words($w);
}

# the verdict: (class, sentence, note). Never "safe"; a null verdict is neutral, never the good look.
# a factor as text: 3 significant digits, more when 3 would fall on the wrong side of the wanted factor
# (2.4996 must not read as 2.5 when 2.5 is wanted)
sub _factor ($x, $wanted) {
    for my $d (3 .. 6) {
        my $s = sprintf('%.*g', $d, $x);
        return $s if ((0 + $s >= $wanted) == ($x >= $wanted));
    }
    return sprintf('%.6g', $x);
}

sub verdict ($s) {
    my $ok = $s->{ok};
    return ('unknown', 'Cannot tell: ' . ($s->{note} // 'no tensile strength given, so no safety factor.'), undef) unless defined $ok;
    my $w = $s->{wanted};
    my $before = _factor($s->{governing}, $w);
    my $line = defined $s->{checked}
        ? sprintf('safety factor %s after the cell-size check (%s before)', _factor($s->{checked}, $w), $before)
        : sprintf('safety factor %s', $before);
    return ('check', sprintf('Holds: %s, wanted %s.', $line, $w), $s->{note}) if $ok;
    return ('bad', sprintf('Does not hold: %s, wanted %s.', $line, $w), $s->{note});
}

sub vec3 ($v) { defined $v ? '[' . join(', ', @$v) . ']' : 'not known' }

sub val ($x, $unit, $why) { defined $x ? "$x$unit" : "not known: $why" }

sub picture ($path, $alt) {
    my $u = STLSlicer::Report::data_uri($path);
    return $u eq '' ? '<p>(picture missing)</p>' : '<div class="pic"><img alt="' . esc($alt) . '" src="' . $u . '"></div>';
}

# write($path, %d): d = { name, file, result (the engine's hash, without seconds and files), inputs,
# pictures => { setup, stress, section } (paths), sha256, engine }
sub write ($path, %d) {
    my $r = $d{result};
    my $s = $r->{safety};
    my $in = $d{inputs};
    my ($class, $sentence, $note) = verdict($s);
    my $name = $d{name};
    (my $h = STLSlicer::Report::page_head("Strength check: $name")) =~ s{</style></head><body>\n}{$EXTRA_CSS</style></head><body>\n} or die "no style sheet end";
    $h .= '<h1>' . esc("Strength check: $name") . "</h1>\n";
    my @rep = @{ $r->{mesh}{repaired} // [] };
    $h .= '<p class="meta">' . esc(sprintf('Part file %s. Grid %s cells of %s mm (%s solid). Solved in %s iterations.',
        $d{file}, join(' x ', @{ $r->{grid} }), $r->{cell_mm}, $r->{cells}, $r->{iterations})
        . (@rep ? ' Mesh repaired before the check (a copy was used).' : '')) . "</p>\n";

    my $cls = $class eq 'check' ? 'check' : "check $class";
    $h .= qq{<div class="$cls"><h2 style="margin-top:0">} . esc($sentence) . "</h2>\n"
        . ($note ? '<p>' . esc(ucfirst $note) . '</p>' : '') . "</div>\n";

    # 1. check this first: the setup picture, the fixes and loads in words, the notes
    $h .= "<h2>Check this first</h2>\n";
    $h .= '<p class="legend">Orange is held (fixed), purple is loaded, grey is the part, white is empty space. Look at the six views before trusting a number.</p>';
    $h .= picture($d{pictures}{setup}, 'setup: fixed orange, loaded purple, grey elsewhere');
    $h .= '<div class="caps"><span>seen from -x</span><span>seen from +x</span><span>seen from -y</span>'
        . '<span>seen from +y</span><span>seen from -z (below)</span><span>seen from +z (above)</span></div>' . "\n";
    my @fix = map { 'Held ' . where_words($_) . '.' } @{ $in->{fix} };
    my @load = map { 'Loaded: ' . load_words($_) . '.' } @{ $in->{load} };
    $h .= '<ul>' . join('', map { '<li>' . esc($_) . '</li>' } @fix, @load) . "</ul>\n";
    if (length($in->{notes} // '')) {
        $h .= "<h3>Notes: the assistant's reading of the request (not checked by the engine)</h3>\n"
            . '<div class="notes">' . esc($in->{notes}) . "</div>\n";
    }

    # 2. the stress, its colour bar, the peak, the section
    my $peak = $r->{stress}{peak_mpa};
    my $half = defined $peak ? sprintf('%.4f', $peak / 2) : undef;
    $h .= "<h2>Stress</h2>\n";
    $h .= picture($d{pictures}{stress}, 'stress: blue at 0, red at the peak');
    $h .= '<div class="caps"><span>seen from -x</span><span>seen from +x</span><span>seen from -y</span>'
        . '<span>seen from +y</span><span>seen from -z (below)</span><span>seen from +z (above)</span></div>' . "\n";
    $h .= '<div class="bar"></div><div class="barlab"><span>0 MPa</span><span>half: ' . esc($half // 'not known')
        . ' MPa</span><span>peak: ' . esc($peak // 'not known') . ' MPa</span></div>' . "\n";
    $h .= '<p>Peak ' . esc(val($peak, ' MPa', 'no stress')) . ' (' . esc($r->{stress}{criterion}) . ') at '
        . esc(vec3($r->{stress}{at_mm})) . " mm.</p>\n";
    $h .= picture($d{pictures}{section}, 'cutting planes through the peak cell');
    $h .= '<p class="legend">Cutting planes x, y and z through the peak cell, the same colour scale.</p>' . "\n";

    # 3. the numbers
    my $c = $r->{compare} // {};
    my $cmp = defined $c->{peak_mpa} ? sprintf('%s MPa at %s mm (change %s %%)', $c->{peak_mpa}, $c->{cell_mm}, $c->{change_pct})
            : defined $c->{refused} ? "not done: $c->{refused}"
            : 'not done: --no-compare';
    my $ac = $r->{across_layers};
    my @rows = (
        ['criterion', $r->{stress}{criterion} . ($r->{stress}{criterion_note} ? " ($r->{stress}{criterion_note})" : '')],
        ['peak stress (criterion)', val($peak, ' MPa', 'no stress')],
        ['von Mises peak', val($r->{stress}{vm_peak_mpa}, ' MPa', 'no stress')],
        ['largest principal peak', val($r->{stress}{principal_peak_mpa}, ' MPa', 'no stress')],
        ['across the layers: peak', val($ac->{peak_mpa}, ' MPa', 'no stress')],
        ['across the layers: allowed', val($ac->{allowed_mpa}, ' MPa', 'no tensile strength given')],
        ['across the layers: factor', val($ac->{safety}, '', 'no tensile strength given, or no tension across the layers')],
        ['factor in plane', val($s->{in_plane}, '', 'no tensile strength given')],
        ['governing factor', val($s->{governing}, '', 'no tensile strength given')],
        ['factor after the cell-size check', defined $s->{checked} ? $s->{checked} : 'no reduction (no coarser run, or the peak moved 15 % or less)'],
        ['wanted factor', val($s->{wanted}, '', 'none')],
        ['displacement (largest node)', val($r->{displacement_mm}, ' mm', 'no modulus given (--modulus-mpa or the resin\'s datasheet)')],
        ['cell size', val($r->{cell_mm}, ' mm', 'none')],
        ['cells (solid)', val($r->{cells}, '', 'none')],
        ['voxel volume', val($r->{voxel_volume_pct}, ' % of the mesh', 'none')],
        ['peak at 1.5 x cell', $cmp],
        ['solver iterations, relative residual', sprintf('%d, %.1e', $r->{iterations}, $r->{solver_rel_res})],
    );
    $h .= "<h2>Numbers</h2>\n<div class=\"wide\"><table>\n";
    $h .= '<tr><th>quantity</th><th>value</th></tr>' . "\n";
    $h .= join('', map { '<tr><td>' . esc($_->[0]) . '</td><td style="text-align:left">' . esc($_->[1]) . "</td></tr>\n" } @rows);
    $h .= "</table></div>\n";

    # 4. risks, what is missing, the limits (always visible)
    my @risks = @{ $r->{risks} };
    $h .= "<h2>Risks</h2>\n" . (@risks ? '<ul>' . join('', map { '<li>' . esc($_) . '</li>' } @risks) . "</ul>\n" : "<p>None from the engine.</p>\n");
    my @missing = @{ $r->{missing} };
    if (@missing) {
        $h .= "<h2>Not known</h2>\n<ul>" . join('', map { '<li>' . esc($_) . '</li>' } @missing) . "</ul>\n";
    }
    $h .= "<h2>Limits</h2>\n<ul>" . join('', map { '<li>' . esc($_) . '</li>' } @{ $r->{limits} }) . "</ul>\n";

    # 5. footer: the sources, the engine, the input hash
    my %src = %{ $r->{material}{sources} // {} };
    my $srcs = join('; ', map { "$_ from $src{$_}" } sort keys %src);
    $h .= '<footer>' . esc(sprintf('stl-strength (printkit %s). Input %s, SHA-256 %s. Material: %s.',
        $d{engine}, $d{file}, $d{sha256}, $srcs eq '' ? 'none given' : $srcs)) . "</footer>\n</body></html>\n";

    open my $fh, '>:raw:utf8', "$path.tmp" or die "cannot write $path: $!\n";
    print $fh $h; close $fh or die "cannot write $path: $!\n";
    rename "$path.tmp", $path or die "cannot rename $path: $!\n";
}

1;
