package STLSlicer::Strength;
# stl-strength (PLAN M12): the policy of the CLI. The engine (src/strength*.c, through the XS
# calls _strength_run, _strength_auto_cell, _strength_bytes) does the voxels, the pieces, the solve
# and the renders; this module reads the options, picks the cell and the criterion, works out the
# safety factors and the risks, and writes the PNG sheets (Orient::write_png).
#
# Units: mm, N, MPa. Nothing is invented: a value that is not given (and not in the resin's
# datasheet) is null and listed in `missing`.
use v5.36;
use File::Spec;
use File::Temp ();
use Time::HiRes ();
use POSIX ();
use JSON::PP ();
use File::Path ();
use File::Basename ();
use Digest::SHA ();
use Encode ();
use STLSlicer;
use STLSlicer::StrengthReport ();
use STLSlicer::Mesh;
use STLSlicer::Orient ();
use STLSlicer::Profile;
use STLSlicer::Job ();

our $BIG_E = 2000;            # solved with this when no modulus is given (stress from force loads does not depend on E)
our $FINE_CELLS = 1.5e6;      # auto cell: about this many cells in the bounding box
our $CELL_MIN = 0.05;
our $CELL_MAX = 5;
our $MB = 1048576;
our $ELONG_VM = 20;           # von Mises above this elongation (%), largest principal at or below it
our $TOL = 1e-6;
our $COMPARE_PCT = 15;        # the peak moving more than this with a 1.5 x cell is a risk
our $THIN_SHARE = 0.02;       # share of solid under 3 cells thick that is a risk
our $VOL_PCT = 3;             # voxel volume off the mesh volume by more than this is a risk
our $SHEET_PX = 320;          # a view's longer side in the PNG sheets
our %LAST_VIEWS;              # the setup views of the last run (read by t/21)

our @LIMITS = (
    'linear and static only: no creep, fatigue, impact, contact or large deflection',
    'about +-30 % at best, for the stress and the deflection (the cell size and the simple criterion come on top)',
    'datasheet values are for coupons cured by the maker\'s method; a print with other settings may be weaker',
    'small holes (under about 3 cells) read low in the voxels: a peak beside one can be understated; check with a finer --cell',
);
our @SIDE_NAMES = ('-x', '+x', '-y', '+y', '-z', '+z');

# argv and file names are bytes; JSON and HTML are text. Decode once, where the text leaves the program.
sub _text ($s) { return $s unless defined $s && !utf8::is_utf8($s); return Encode::decode('UTF-8', $s, Encode::FB_DEFAULT() | Encode::LEAVE_SRC()) }
sub _refuse ($reason, $options = undef) { die { reason => _text($reason), (defined $options ? (options => [map { _text($_) } @$options]) : ()) } }
sub _num_ok ($s) { defined $s && $s =~ m/\A[-+]?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?\z/ }

# a WHERE: a side (-x +x -y +y -z +z) or box:x0,y0,z0,x1,y1,z1 in model mm.
# returns [kind, axis, positive, x0,y0,z0, x1,y1,z1]: kind 0 = side, 1 = box
sub parse_where ($s) {
    my %side = ('-x' => [0, 0], '+x' => [0, 1], '-y' => [1, 0], '+y' => [1, 1], '-z' => [2, 0], '+z' => [2, 1]);
    my @opt = (@SIDE_NAMES, 'box:x0,y0,z0,x1,y1,z1 (mm, the model\'s own coordinates)');
    return [0, @{ $side{$s} }, (0) x 6] if $side{$s};
    if ($s =~ m/\Abox:(.*)\z/) {
        my @n = split /,/, $1, -1;
        _refuse("box '$s' needs six numbers box:x0,y0,z0,x1,y1,z1 in mm", \@opt) unless @n == 6 && !grep { !_num_ok($_) } @n;
        return [1, 0, 0, @n];
    }
    _refuse("bad WHERE '$s': a side or a box", \@opt);
}

# a --load: WHERE=FX,FY,FZ (total N)
sub parse_load ($s) {
    my ($w, $f) = $s =~ m/\A(.*)=([^=]*)\z/ or _refuse("--load '$s' must be WHERE=FX,FY,FZ, such as +z=0,0,-10", ['+z=0,0,-10', 'box:0,0,0,1,1,1=0,0,-5']);
    my @f = split /,/, $f, -1;
    _refuse("--load '$s': the force must be three numbers FX,FY,FZ in N", ['+z=0,0,-10']) unless @f == 3 && !grep { !_num_ok($_) } @f;
    return [@{ parse_where($w) }, @f];
}

# the spec array of the XS: [kind, axis, positive, box 6, force 3]
sub _spec ($w, $force) { [@$w, @{ $force // [0, 0, 0] }] }

# the smaller cell count rule of the engine: n = max(1, floor(extent/h + 0.5))
sub _sha256_file ($path) {
    my $d = Digest::SHA->new(256);
    open my $fh, '<:raw', $path or die "cannot read $path: $!\n";
    $d->addfile($fh);
    close $fh;
    return $d->hexdigest;
}

# write a file whole: a temporary, then rename
sub _write_bytes ($path, $bytes) {
    open my $fh, '>:raw', "$path.tmp" or die "cannot write $path: $!\n";
    print $fh $bytes; close $fh or die "cannot write $path: $!\n";
    rename "$path.tmp", $path or die "cannot rename $path: $!\n";
}

# the part name used when --name is not given: as inspect makes a job name from the file name
sub _default_name_of ($stl) { require STLSlicer::Job; STLSlicer::Job::_default_name($stl) }

sub grid_dims ($ext, $h) { [map { my $n = int($ext->[$_] / $h + 0.5); $n < 1 ? 1 : $n } 0 .. 2] }
sub grid_bytes ($ext, $h) { my $n = grid_dims($ext, $h); STLSlicer::_strength_bytes($n->[0], $n->[1], $n->[2], $h) }

# the smallest cell (0.01 mm steps, from $from up to $CELL_MAX) whose grid fits the cap; undef when none does
sub fit_cell ($ext, $cap, $from) {
    return $from if grid_bytes($ext, $from) <= $cap;
    my ($lo, $hi) = ($from, $from * 2);
    while ($hi < $CELL_MAX && grid_bytes($ext, $hi) > $cap) { $lo = $hi; $hi *= 2 }
    $hi = $CELL_MAX if $hi > $CELL_MAX;
    return undef if grid_bytes($ext, $hi) > $cap;
    for (1 .. 40) { my $mid = ($lo + $hi) / 2; if (grid_bytes($ext, $mid) <= $cap) { $hi = $mid } else { $lo = $mid } }
    return POSIX::ceil($hi * 100) / 100;
}

# the engine's refusal text, as a reason with the options that fix it
sub _engine_refusal ($msg) {
    $msg =~ s/\s+\z//;
    my @opt;
    if ($msg =~ m/a loaded piece is not held by any fixed face/) {
        @opt = ('add a --fix on the loaded piece (a face or a box of nodes that holds it: three nodes not on one line)',
                'or move the --load onto a piece that a --fix holds');
    } elsif ($msg =~ m/nothing is fixed firmly/) {
        @opt = ('a --fix must be a face or a box of nodes that holds the part: an edge line of nodes does not hold it');
    } elsif ($msg =~ m/memory cap/) {
        @opt = ('a coarser --cell, or a larger --mem-max');
    } elsif ($msg =~ m/no convergence/) {
        @opt = ('a coarser --cell, or check the --fix and --load (a part with no fixed face in a direction gives no convergence)');
    }
    _refuse($msg, @opt ? \@opt : undef);
}

# a stress or a length rounded for the JSON: positions to 0.001 mm, stresses to 4 places (sprintf)
sub _r3v ($v) { defined $v ? [map { _r3($_) } @$v] : undef }
sub _r3 ($x) { my $r = 0 + sprintf('%.3f', $x); $r == 0 ? 0 : $r }
sub _r4 ($x) { defined $x ? do { my $r = 0 + sprintf('%.4f', $x); $r == 0 ? 0 : $r } : undef }

# the safety verdict: (ok, note). ok is 1 (true), 0 (false) or undef (null). governing: the plain factor
# (undef when no strength is given). change_pct: the peak's change with the 1.5 x cell (undef when that
# run was refused or skipped). The note says why whenever ok is null or the uncertainty was applied.
#  - a change above $COMPARE_PCT: the factor is divided by (1 + |change|/100). Still >= wanted: true;
#    the plain factor below wanted: false; in between: null.
#  - a usable coarser run within the limit: the plain factor decides.
#  - no usable coarser run: below wanted is false; at or above 2 x wanted is true; in between is null.
sub safety_verdict ($governing, $wanted, $change_pct = undef) {
    return (undef, 'no tensile strength given (--strength-mpa or the resin datasheet tensile_mpa): no safety factor')
        unless defined $governing;
    if (defined $change_pct && abs($change_pct) > $COMPARE_PCT) {
        my $div = 1 + abs($change_pct) / 100;
        my $f = $governing / $div;
        my $why = sprintf('the peak moved %+.1f %% with a 1.5 x cell, so the factor is divided by %.3f (%.3f to %.3f)',
                          $change_pct, $div, $governing, $f);
        return (1, "$why, still at or above the wanted $wanted", $f) if $f >= $wanted;
        return (0, "$why, and the plain factor is below the wanted $wanted", $f) if $governing < $wanted;
        return (undef, "$why, which straddles the wanted $wanted, so the verdict is null", $f);
    }
    return ($governing >= $wanted ? 1 : 0, undef) if defined $change_pct;
    return (0, undef) if $governing < $wanted;
    return (1, 'the coarser run (1.5 x cell) was refused or skipped, and the factor is at least twice the wanted')
        if $governing >= 2 * $wanted;
    return (undef, sprintf('the coarser run (1.5 x cell) was refused or skipped, so the factor %.3f is not checked against the peak, and it is under twice the wanted %s',
                           $governing, $wanted));
}

sub _sheet ($views, $cols, $rows) {
    my $gut = 8;
    my ($cw, $ch) = (0, 0);
    my @k;
    for my $v (@$views) {
        my $k = int($SHEET_PX / ($v->{w} > $v->{h} ? $v->{w} : $v->{h}));
        $k = 1 if $k < 1;
        push @k, $k;
        $cw = $v->{w} * $k if $v->{w} * $k > $cw;
        $ch = $v->{h} * $k if $v->{h} * $k > $ch;
    }
    my ($W, $H) = ($cols * $cw + ($cols + 1) * $gut, $rows * $ch + ($rows + 1) * $gut);
    my $img = "\xff" x ($W * $H * 3);
    for my $i (0 .. $#$views) {
        my ($v, $k) = ($views->[$i], $k[$i]);
        my ($col, $row) = ($i % $cols, int($i / $cols));
        my $ox = $gut + $col * ($cw + $gut) + int(($cw - $v->{w} * $k) / 2);
        my $oy = $gut + $row * ($ch + $gut) + int(($ch - $v->{h} * $k) / 2);
        for my $y (0 .. $v->{h} * $k - 1) {
            my $src = substr($v->{rgb}, int($y / $k) * $v->{w} * 3, $v->{w} * 3);
            my $line = join '', map { substr($src, $_ * 3, 3) x $k } 0 .. $v->{w} - 1;
            substr($img, (($oy + $y) * $W + $ox) * 3, length $line) = $line;
        }
    }
    return ($img, $W, $H);
}

# the six views (setup or stress) or the sections, from the engine's renders
sub _views ($r, $kind) { [map { _upright($_, $kind eq 'section') } grep { $_->{view} eq $kind } @{ $r->{renders} }] }

# The engine's y images have x up (their axes are z, then x), so they are mapped here to z up. Seen from
# +y (z up) +x points left; seen from -y, and in the y section, +x points right. True views, not mirrored.
# The engine's image of a side from -y (or +y) has z mirrored; a section has no mirror. x and z views and
# the z views are the engine's own and are returned unchanged.
sub _upright ($v, $section) {
    return $v unless $v->{axis} == 1;
    my ($w, $h) = ($v->{w}, $v->{h});
    my ($nx, $nz) = ($h, $w);                 # the engine's image: x = height (down), z = width
    my $mirror = $section ? 0 : !$v->{positive};
    my $from_pos = !$section && $v->{positive};
    my $rgb = "\xff" x ($nx * $nz * 3);
    for my $py (0 .. $h - 1) {
        my $x = $h - 1 - $py;
        for my $px (0 .. $w - 1) {
            my $z = $mirror ? $nz - 1 - $px : $px;
            my $tx = $from_pos ? $nx - 1 - $x : $x;
            my $ty = $nz - 1 - $z;
            substr($rgb, ($ty * $nx + $tx) * 3, 3) = substr($v->{rgb}, ($py * $w + $px) * 3, 3);
        }
    }
    return { %$v, w => $nx, h => $nz, rgb => $rgb };
}

# run(stl, fix => [WHERE], load => [WHERE=F], resin, modulus_mpa, strength_mpa, elongation_pct, nu, safety,
#     layer_dir => [x,y,z], interlayer, cell, scale, dir, threads, mem_max_mb, compare, progress) -> hash
# dies with { reason, options } for a refusal
sub run (%o) {
    my $stl = $o{stl};
    my $start = Time::HiRes::time();
    _refuse('--stl is required') unless defined $stl && length $stl;
    _refuse("stl file '$stl' does not exist or is not readable") unless -f $stl && -r _;
    _refuse('--fix WHERE is required: a side (-x +x -y +y -z +z) or box:x0,y0,z0,x1,y1,z1 (a fixed face holds the part)',
            ['-z', 'box:x0,y0,z0,x1,y1,z1']) unless @{ $o{fix} // [] };
    _refuse('--load WHERE=FX,FY,FZ is required (the forces in N, total per --load)', ['+x=0,0,-10']) unless @{ $o{load} // [] };
    _refuse("--dir '$o{dir}' does not exist") if defined $o{dir} && !-d $o{dir};
    _refuse('--name needs --dir (the folder the report goes into)') if defined $o{name} && !defined $o{dir};
    _refuse("name '$o{name}' must be 1-64 letters, digits, '.', '_' or '-'", ['--name part-1'])
        if defined $o{name} && !STLSlicer::Job::_name_ok($o{name});
    my $part = $o{name} // _default_name_of($stl);
    # --notes is UTF-8 text: decoded strictly once; the 2000 limit counts characters
    my $notes = '';
    if (defined $o{notes}) {
        $notes = eval { Encode::decode('UTF-8', $o{notes}, Encode::FB_CROAK() | Encode::LEAVE_SRC()) }
            // _refuse('--notes is not valid UTF-8', ["plain text in UTF-8, for example: --notes 'hook, 2 kg bag'"]);
    }
    _refuse('notes are too long (at most 2000 characters)', ['a shorter --notes']) if length $notes > 2000;
    my $out = $o{dir};
    if (defined $o{name}) {
        $out = File::Spec->catdir($o{dir}, $o{name});
        if (-d $out) {
            opendir my $dh, $out or die "cannot read $out: $!\n";
            my @have = grep { !m/\A\.\.?\z/ } readdir $dh;
            closedir $dh;
            _refuse("folder $out has other content and is not a stl-strength folder (no strength.json): choose another name",
                    ['--name another-name (a folder made by stl-strength is overwritten)']) if @have && !-f "$out/strength.json";
        }
    }
    _refuse('--nu must be 0 <= nu < 0.5', ['--nu 0.35']) if defined $o{nu} && !($o{nu} >= 0 && $o{nu} < 0.5);
    _refuse('--safety must be above 0') if defined $o{safety} && !($o{safety} > 0);
    _refuse('--interlayer must be above 0 and at most 1', ['--interlayer 0.7']) if defined $o{interlayer} && !($o{interlayer} > 0 && $o{interlayer} <= 1);
    _refuse('--modulus-mpa must be above 0') if defined $o{modulus_mpa} && !($o{modulus_mpa} > 0);
    _refuse('--strength-mpa must be above 0') if defined $o{strength_mpa} && !($o{strength_mpa} > 0);
    _refuse('--elongation-pct must be 0 or more') if defined $o{elongation_pct} && !($o{elongation_pct} >= 0);
    _refuse('--mem-max must be from 16 to 65536 MB') if defined $o{mem_max_mb} && !($o{mem_max_mb} >= 16 && $o{mem_max_mb} <= 65536);
    my $threads = $o{threads} // $ENV{STL2GOO_THREADS} // 4;
    _refuse('threads must be from 1 to 64') unless $threads =~ m/\A\d+\z/ && $threads >= 1 && $threads <= 64;

    my @fix = map { _spec(parse_where($_), undef) } @{ $o{fix} };
    my @load = map { parse_load($_) } @{ $o{load} };
    my $fsum = 0; $fsum += abs($_) for map { @{$_}[9 .. 11] } @load;
    _refuse('zero force: every --load has FX,FY,FZ = 0, so nothing is loaded', ['--load +z=0,0,-10']) unless $fsum > 0;

    # the resin's datasheet values, under the options
    my (%mat, %src);
    if (defined $o{resin}) {
        my $rs = eval { STLSlicer::Profile->new->resin($o{resin}) };
        _refuse(ref $@ ? $@->{reason} : "resin '$o{resin}': $@") if $@;
        my %ds = %{ ref $rs->{datasheet} eq 'HASH' ? $rs->{datasheet} : {} };
        my %field = (strength_mpa => 'tensile_mpa', elongation_pct => 'elongation_pct', modulus_mpa => 'flexural_modulus_mpa');
        for my $k (keys %field) {
            my $v = $ds{ $field{$k} };
            next unless defined $v;
            $v = $v->[0] if ref $v eq 'ARRAY';         # a range: the lower end
            next unless _num_ok($v);
            $mat{$k} = 0 + $v;
            $src{$k} = "resin $o{resin} datasheet.$field{$k}" . (ref $ds{ $field{$k} } ? ' (lower end of the range)' : '');
        }
    }
    for my $k (qw(strength_mpa elongation_pct modulus_mpa)) {
        next unless defined $o{$k};
        $mat{$k} = $o{$k};
        $src{$k} = 'option';
    }

    # the mesh, checked and repaired as at inspect; the repaired copy only when it changed
    my $scale = $o{scale} // 1;
    my $tmpdir = File::Temp::tempdir(CLEANUP => 1);
    my $mc = eval { STLSlicer::Mesh::check($stl, scale => $scale, out => "$tmpdir/repaired.stl") };
    _refuse(ref $@ ? $@->{reason} : "cannot read the mesh: $@") unless $mc;
    my $use = $mc->{changed} ? "$tmpdir/repaired.stl" : $stl;
    my $mi = STLSlicer::mesh_info($use);
    my @ext = map { $mi->{max}[$_] - $mi->{min}[$_] } 0 .. 2;
    my $mem_cap = ($o{mem_max_mb} // 2048) * $MB;

    # the cell
    my $cell;
    if (defined $o{cell}) {
        _refuse("--cell must be from $CELL_MIN to $CELL_MAX mm", ["--cell between $CELL_MIN and $CELL_MAX"]) unless $o{cell} >= $CELL_MIN && $o{cell} <= $CELL_MAX;
        $cell = $o{cell};
    } else {
        $cell = STLSlicer::_strength_auto_cell($use, $FINE_CELLS);
        $cell = $CELL_MIN if $cell < $CELL_MIN;
    }
    if (grid_bytes(\@ext, $cell) > $mem_cap) {
        my $fit = fit_cell(\@ext, $mem_cap, $cell);
        my $mb = sprintf('%.0f', grid_bytes(\@ext, $cell) / $MB);
        _refuse(sprintf('the grid at %g mm needs about %s MB, over --mem-max %d MB', $cell, $mb, $mem_cap / $MB),
                [defined $fit ? sprintf('--cell %g (the smallest cell that fits)', $fit) : "no cell from $CELL_MIN to $CELL_MAX mm fits: raise --mem-max"]);
    }

    # the material used for the solve
    my $E_used = $mat{modulus_mpa} // $BIG_E;
    my $nu = $o{nu} // 0.35;
    my $elong = $mat{elongation_pct};
    my $use_vm = defined $elong && $elong > $ELONG_VM;
    my $crit = $use_vm ? 'von Mises' : 'largest principal';
    my @dir = @{ $o{layer_dir} // [0, 0, 1] };
    my $dl = sqrt($dir[0] ** 2 + $dir[1] ** 2 + $dir[2] ** 2);
    _refuse('--layer-dir must be three numbers, not all zero', ['--layer-dir 0,0,1']) unless $dl > 0;
    my @ndir = map { $_ / $dl } @dir;
    my $strength = $mat{strength_mpa};

    my %ropts = (threads => $threads, tol => $TOL, mem_max => $mem_cap, E => $E_used, nu => $nu,
                 ldx => $ndir[0], ldy => $ndir[1], ldz => $ndir[2], half => defined $strength ? $strength / 2 : 0,
                 progress => $o{progress} ? 1 : 0);
    my $solve = sub ($h, $render) {
        my $r = eval { STLSlicer::_strength_run($use, $h, \%ropts, \@fix, \@load, $use_vm ? 1 : 0, $render ? 1 : 0) };
        if (my $e = $@) { chomp $e; $e =~ s/\s+at \S+ line \d+\.?\z//; _engine_refusal($e) }
        return $r;
    };
    my $r = $solve->($cell, 1);
    our %LAST_VIEWS = (setup => _views($r, 'setup'));     # the last run's setup views (for the tests)

    # the second cell (1.5 x), the same fixes and loads
    my ($compare, $cmp_change);   # cmp_change: the unrounded change of the peak with the 1.5 x cell (%)
    if ($o{compare} // 1) {
        my $c2 = $cell * 1.5;
        my $r2 = eval { $solve->($c2, 0) };
        if (my $e = $@) {
            my $why = ref $e ? $e->{reason} : $e;
            $compare = { cell_mm => $c2 + 0, refused => $why };
        } else {
            my $p1 = $r->{crit_peak_mpa}; my $p2 = $r2->{crit_peak_mpa};
            my $pc = $p1 != 0 ? ($p2 - $p1) / abs($p1) * 100 : 0;
            my $uc = $r->{umax_mm} != 0 ? ($r2->{umax_mm} - $r->{umax_mm}) / abs($r->{umax_mm}) * 100 : 0;
            $cmp_change = $pc;
            $compare = { cell_mm => $c2 + 0, peak_mpa => _r4($p2), change_pct => 0 + sprintf('%.2f', $pc), umax_change_pct => 0 + sprintf('%.2f', $uc) };
        }
    }

    # the stress: the criterion and both maxima (stresses to 4 places, positions to 0.001 mm)
    my $peak = $r->{crit_peak_mpa};
    my $cell_mm = $r->{cell_mm};
    my %stress = (criterion => $crit, peak_mpa => _r4($peak), at_mm => _r3v($r->{crit_at_mm}),
                  vm_peak_mpa => _r4($r->{vm_peak_mpa}), vm_at_mm => _r3v($r->{vm_at_mm}),
                  principal_peak_mpa => _r4($r->{s1_peak_mpa}), principal_at_mm => _r3v($r->{s1_at_mm}));
    $stress{criterion_note} = 'elongation unknown: the largest principal stress is the criterion' unless defined $elong;

    # across the layers (normal stress along layer_dir)
    my $snp = $r->{sn_peak_mpa};
    my $allowed = defined $strength ? $strength * ($o{interlayer} // 0.7) : undef;
    my %across = (dir => \@ndir, peak_mpa => _r4($snp), at_mm => _r3v($r->{sn_at_mm}), allowed_mpa => _r4($allowed));
    my $across_safety;
    if ($snp <= 0) { $across{note} = 'none: no tension across the layers'; $across{safety} = undef }
    elsif (defined $allowed) { $across_safety = $allowed / $snp; $across{safety} = 0 + sprintf('%.6g', $across_safety) }
    else { $across{safety} = undef }

    my $in_plane = (defined $strength && $peak > 0) ? $strength / $peak : undef;
    my @sf = grep { defined } ($in_plane, $across_safety);
    my $governing; for (@sf) { $governing = $_ if !defined $governing || $_ < $governing }
    my $wanted = $o{safety} // 2.5;
    my ($ok, $ok_note, $checked) = safety_verdict($governing, $wanted, $cmp_change);
    # factors go to the JSON with 6 significant digits, so the headline can tell a rounded 2.5 from 2.4996
    my %safety = (in_plane => defined $in_plane ? 0 + sprintf('%.6g', $in_plane) : undef,
                  across_layers => $across{safety}, governing => defined $governing ? 0 + sprintf('%.6g', $governing) : undef,
                  checked => defined $checked ? 0 + sprintf('%.6g', $checked) : undef,
                  wanted => $wanted + 0,
                  ok => !defined $ok ? undef : $ok ? JSON::PP::true : JSON::PP::false);
    $safety{note} = $ok_note if defined $ok_note;

    # what is missing, what is at risk
    my @missing;
    push @missing, 'tensile strength (--strength-mpa, or the resin datasheet tensile_mpa): no safety factor is given'
        unless defined $strength;
    push @missing, 'modulus (--modulus-mpa, or the resin datasheet flexural_modulus_mpa): solved with E = 2000 MPa; displacement_mm is not reported'
        unless defined $mat{modulus_mpa};
    push @missing, 'elongation at break (--elongation-pct): the largest principal stress is the criterion'
        unless defined $elong;
    my @risks;
    push @risks, sprintf('%d loose piece(s), %.1f mm^3 in all, not held by any fixed face: left out of the solve (check the --fix)', $r->{dropped}, $r->{dropped_mm3})
        if $r->{dropped};
    push @risks, sprintf('%d loaded loose piece(s) under 0.5 %% of the solid were dropped as crumbs: each load is spread over the rest of the part (check the --load)', $r->{crumbs_loaded})
        if $r->{crumbs_loaded};
    if ($r->{thin_share} > $THIN_SHARE) {
        my $fine = POSIX::ceil($cell / 2 * 100) / 100;
        push @risks, sprintf('%.1f %% of the part is under 3 cells thick: bending there is not resolved; use --cell %g or finer', $r->{thin_share} * 100, $fine < $CELL_MIN ? $CELL_MIN : $fine);
    }
    my $vol_pct = $r->{mesh_mm3} > 0 ? $r->{vox_mm3} / $r->{mesh_mm3} * 100 : 0;
    push @risks, sprintf('voxel volume is %.1f %% of the mesh volume: the cell does not fit the walls; use a finer --cell', $vol_pct)
        if abs($vol_pct - 100) > $VOL_PCT;
    push @risks, sprintf('safety %.2f is below the wanted %.2f', $governing, $wanted) if defined $governing && $governing < $wanted;
    if ($r->{edge} ne 'none') {
        push @risks, sprintf('the peak is within 2 cells of a %s face, where a rigid clamp overstates stress: the peak there is not a design value', $r->{edge} eq 'both' ? 'fixed and loaded' : $r->{edge});
    }
    if ($compare && defined $compare->{change_pct}) {
        push @risks, sprintf('the peak depends on the cell size: %+.1f %% with a 1.5 x cell (%.2f to %.2f MPa); treat it as uncertain; use a finer --cell',
                             $compare->{change_pct}, $peak, $compare->{peak_mpa}) if abs($cmp_change) > $COMPARE_PCT;
    } elsif ($compare) {
        push @risks, "the coarser run (1.5 x cell) was refused: $compare->{refused}";
    }

    my $displacement = defined $mat{modulus_mpa} ? $r->{umax_mm} + 0 : undef;
    my %result = (
        ok => JSON::PP::true,
        stl => _text(File::Spec->rel2abs($stl)),
        mesh => { repaired => $mc->{repaired}, problems => $mc->{problems}, counts => $mc->{counts} },
        grid => [$r->{nx}, $r->{ny}, $r->{nz}],
        cell_mm => $cell + 0,
        cells => $r->{cells},
        voxel_volume_pct => 0 + sprintf('%.2f', $vol_pct),
        stress => \%stress,
        across_layers => \%across,
        safety => \%safety,
        displacement_mm => defined $displacement ? 0 + sprintf('%.5f', $displacement) : undef,
        share_above_half_strength => defined $strength ? $r->{share_above_half} : undef,
        pieces => { pieces => $r->{pieces}, dropped => $r->{dropped}, dropped_mm3 => $r->{dropped_mm3} + 0,
                    crumbs_loaded => $r->{crumbs_loaded}, fixed_nodes => $r->{fixed_nodes}, load_nodes => $r->{load_nodes}, thin_share => 0 + sprintf('%.4f', $r->{thin_share}) },
        material => { E_mpa => $mat{modulus_mpa}, E_used_mpa => $E_used + 0, nu => $nu + 0, strength_mpa => $strength,
                      elongation_pct => $elong, sources => \%src },
        iterations => $r->{iterations}, solver_rel_res => $r->{rel_res} + 0,
        compare => $compare // { skipped => '--no-compare' },
        risks => \@risks, missing => \@missing, limits => [@LIMITS],
        inputs => { fix => [@{ $o{fix} }], load => [@{ $o{load} }], layer_dir => [@dir], interlayer => 0 + ($o{interlayer} // 0.7),
                    safety => 0 + $wanted, scale => 0 + $scale, notes => $notes },
    );

    # the output: with --dir, the pictures, strength.json and report.html go into $out (DIR, or DIR/NAME),
    # and files lists them in the form stl2goo uses (the folder as given, report first)
    my (@files, @pics);
    if (defined $o{dir}) {
        File::Path::make_path($out);
        my %spec = (setup => ['setup', 3, 2, 'setup.png', '-x +x -y +y -z +z (3 x 2): fixed orange, loaded purple, grey elsewhere', undef],
                    stress => ['stress', 3, 2, 'stress.png', '-x +x -y +y -z +z (3 x 2): ' . ($use_vm ? 'von Mises' : 'largest principal') . ' stress, blue at 0 to red at the peak', $peak],
                    section => ['section', 3, 1, 'section.png', 'cutting planes x, y, z through the peak cell (3 across): the same colour scale', $peak]);
        my %pic_path;
        for my $what (qw(setup stress section)) {
            my ($kind, $cols, $rows, $file, $order, $scale) = @{ $spec{$what} };
            my ($img, $W, $H) = _sheet(_views($r, $kind), $cols, $rows);
            my $path = File::Spec->catfile($out, $file);
            STLSlicer::Orient::write_png($path, $W, $H, $img);
            $pic_path{$what} = $path;
            push @pics, { file => _text($path), what => $what, order => $order, scale_max_mpa => _r4($scale) };
        }
        my %j = %result;
        delete @j{qw(seconds files next pictures)};
        my $json_path = File::Spec->catfile($out, 'strength.json');
        _write_bytes($json_path, JSON::PP->new->canonical->pretty->utf8->encode(\%j));
        my $report = File::Spec->catfile($out, 'report.html');
        my $sha = _sha256_file($stl);
        STLSlicer::StrengthReport::write($report, name => $part, file => _text(File::Basename::basename($stl)), result => \%j,
            inputs => $result{inputs}, pictures => \%pic_path, sha256 => $sha, engine => $STLSlicer::VERSION);
        @files = map { _text($_) } ($report, $json_path, map { $_->{file} } @pics);
        $result{files} = \@files;
        $result{pictures} = \@pics;
        $result{next} = "show the user report.html; in the setup picture check that orange is fixed and purple is loaded, and the list of fixes and loads is right, before trusting a number";
    } else {
        $result{next} = 'rerun with --dir DIR (and --name) for the pictures and report.html; check the fixes and loads in the setup picture before trusting a number';
    }
    $result{seconds} = 0 + sprintf('%.2f', Time::HiRes::time() - $start);
    return \%result;
}

1;
