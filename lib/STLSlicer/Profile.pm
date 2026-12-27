package STLSlicer::Profile;
# Printer and resin profiles (JSON) -> engine parameters, with validation.
use v5.36;
use JSON::PP ();
use STLSlicer::Text ();
use File::Spec;
use File::Basename qw(dirname);

# profile directories: dir => '...' or STL2GOO_PROFILES (a ':'-separated list,
# first match wins; new profiles go to the first), then the built-in ones
sub new ($class, %o) {
    # the repo's profiles/, from lib/STLSlicer/ or from blib/lib/STLSlicer/ after make
    my $here = dirname(File::Spec->rel2abs(__FILE__));
    my ($builtin) = grep { -d } map { File::Spec->catdir($here, (File::Spec->updir) x $_, 'profiles') } 2, 3;
    $builtin //= File::Spec->catdir($here, File::Spec->updir, File::Spec->updir, 'profiles');
    my @dirs = grep { length } split m/:/, ($o{dir} // $ENV{STL2GOO_PROFILES} // '');
    push @dirs, $builtin unless grep { File::Spec->rel2abs($_) eq File::Spec->rel2abs($builtin) } @dirs;
    return bless { dirs => \@dirs }, $class;
}

sub dir ($self) { $self->{dirs}[0] }
sub dirs ($self) { @{ $self->{dirs} } }

sub _id_ok ($id) { defined $id && $id =~ m/\A[a-z0-9][a-z0-9._-]{0,63}\z/ }

sub path ($self, $kind, $id) {
    for my $d (@{ $self->{dirs} }) { my $f = File::Spec->catfile($d, $kind, "$id.json"); return $f if -f $f }
    return undef;
}

sub _read ($self, $kind, $id) {
    die { reason => "profile id must be a lower-case word: '$id'", options => [$self->list($kind)] } unless _id_ok($id);
    my $f = $self->path($kind, $id);
    open my $fh, '<:raw', ($f // '/nonexistent') or die { reason => "no $kind profile '$id'", options => [$self->list($kind)] };
    local $/; my $txt = <$fh>; close $fh;
    my $j = eval { STLSlicer::Text::bytes(JSON::PP->new->utf8->relaxed(0)->decode($txt)) };
    die { reason => "$kind profile '$id' is not valid JSON: $@" } unless $j;
    return $j;
}

sub list ($self, $kind) {
    my %ids;
    for my $d (@{ $self->{dirs} }) {
        opendir my $dh, File::Spec->catdir($d, $kind) or next;
        $ids{$_} = 1 for map { s/\.json\z//r } grep { m/\A[a-z0-9][a-z0-9._-]*\.json\z/ } readdir $dh;
    }
    return sort keys %ids;
}

sub printer ($self, $id) { $self->_read('printers', $id) }
sub resin   ($self, $id) { $self->_read('resins', $id) }

sub _num ($v, $what, $min, $max) {
    die { reason => "$what is missing" } unless defined $v;
    die { reason => "$what must be a number between $min and $max (got $v)" }
        unless $v =~ m/\A-?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?\z/ && $v >= $min && $v <= $max;
    return 0 + $v;
}

# adaptive lift, from the resin family: a layer whose load (cured area plus the suction cups over it) is at or
# below small_mm2 lifts at fast x the first-stage speed (never faster than the second stage), at large_mm2 and
# above at slow x and extra_mm higher, blended in between; a layer more than jump_mm2 larger than the one below
# counts as large (0: off)
sub adaptive_lift ($a) {
    die { reason => "adaptive_lift must be an object {small_mm2, large_mm2, fast, slow, extra_mm, jump_mm2}" } unless ref $a eq 'HASH';
    my %r = (small_mm2 => _num($a->{small_mm2} // 200, 'adaptive lift small_mm2', 0, 30000),
             large_mm2 => _num($a->{large_mm2} // 2000, 'adaptive lift large_mm2', 0, 30000),
             fast => _num($a->{fast} // 1.5, 'adaptive lift fast', 1, 4),
             slow => _num($a->{slow} // 0.6, 'adaptive lift slow', 0.2, 1),
             extra_mm => _num($a->{extra_mm} // 2, 'adaptive lift extra_mm', 0, 10),
             jump_mm2 => _num($a->{jump_mm2} // 0, 'adaptive lift jump_mm2', 0, 30000));
    die { reason => "adaptive lift large_mm2 ($r{large_mm2}) must be above small_mm2 ($r{small_mm2})" } unless $r{large_mm2} > $r{small_mm2};
    return \%r;
}

sub _motion ($m, $waits, $what) {
    my %r;
    for (qw(before_lift after_lift after_retract)) { $r{"${_}_s"} = _num($waits->{$_}, "$what wait $_", 0, 600) }
    for my $k (qw(lift lift2 retract retract2)) {
        my $pair = $m->{$k};
        die { reason => "$what $k must be [mm, mm/min]" } unless ref $pair eq 'ARRAY' && @$pair == 2;
        $r{"${k}_mm"}    = _num($pair->[0], "$what $k distance", 0, 50);
        $r{"${k}_speed"} = _num($pair->[1], "$what $k speed", 0, 1000);
    }
    return \%r;
}

# rasterizer threads: STL2GOO_THREADS (1..64), default 4 so inference keeps the
# rest of the machine; the .goo is the same for any count
sub _threads () {
    my $t = $ENV{STL2GOO_THREADS};
    return 4 unless defined $t && $t =~ m/\A\d+\z/ && $t >= 1;
    return $t > 64 ? 64 : 0 + $t;
}

# params($printer_id, $resin_id, $layer_mm) -> hashref for STLSlicer::slice_goo, or dies with {reason, options}
sub params ($self, $printer_id, $resin_id, $layer_mm = undef) {
    my $pr = $self->printer($printer_id);
    my $rs = $self->resin($resin_id);
    my $fam = $rs->{families}{$printer_id}
        // die { reason => "resin '$resin_id' has no settings for printer '$printer_id'",
                 options => [sort keys %{$rs->{families} // {}}] };
    my @heights = sort { $a <=> $b } keys %{$fam->{layers} // {}};
    die { reason => "resin '$resin_id' has no layer heights for '$printer_id'" } unless @heights;
    $layer_mm //= $heights[0];
    my ($key) = grep { abs($_ - $layer_mm) < 1e-6 } @heights;
    die { reason => "resin '$resin_id' has no calibrated exposure for $layer_mm mm on '$printer_id'",
          options => [map { 0 + $_ } @heights] } unless defined $key;
    my $L = $fam->{layers}{$key};
    my ($rx, $ry) = @{$pr->{resolution_px}};
    my ($sx, $sy, $sz) = @{$pr->{build_mm}};
    my $goo = $pr->{goo} // {};
    die { reason => "printer '$printer_id' has no GOO printer name yet (needs a vendor file)" }
        unless defined $goo->{printer_name} && defined $goo->{printer_type};
    my $bottom = $fam->{bottom} // {};
    my %p = (
        res_x => _num($rx, 'resolution x', 1, 65535), res_y => _num($ry, 'resolution y', 1, 65535),
        size_x => _num($sx, 'build x', 1, 1000), size_y => _num($sy, 'build y', 1, 1000), size_z => _num($sz, 'build z', 1, 1000),
        mirror_x => $pr->{mirror}{x} ? 1 : 0, mirror_y => $pr->{mirror}{y} ? 1 : 0,
        flip_rows => $pr->{raster}{flip_rows} ? 1 : 0, flip_cols => $pr->{raster}{flip_cols} ? 1 : 0,
        printer_name => $goo->{printer_name}, printer_type => $goo->{printer_type},
        profile_name => $rs->{name} // $resin_id,
        layer_mm => _num($key, 'layer height', 0.005, 0.3),
        exposure_s => _num($L->{exposure_s}, 'exposure', 0.1, 300),
        bottom_layers => int(_num($bottom->{layers}, 'bottom layers', 0, 100)),
        bottom_exposure_s => _num($bottom->{exposure_s}, 'bottom exposure', 0.1, 600),
        transition_layers => int(_num($fam->{transition}{layers} // 0, 'transition layers', 0, 100)),
        aa_level => int(_num($fam->{aa_level} // 1, 'aa level', 1, 16)),
        grey_level => int($fam->{grey_level} // 1), blur_level => int($fam->{blur_level} // 0),
        exposure_delay_mode => $fam->{exposure_delay_mode} ? 1 : 0,
        light_off_s => _num($fam->{light_off_s} // 0, 'light off', 0, 600),
        bottom => _motion($fam->{motion_mm_and_mm_min}{bottom}, $fam->{waits_s}{bottom}, 'bottom'),
        normal => _motion($fam->{motion_mm_and_mm_min}{normal}, $fam->{waits_s}{normal}, 'normal'),
        pwm => int(_num($fam->{light_pwm} // 255, 'pwm', 1, 255)),
        bottom_pwm => int(_num($fam->{bottom_light_pwm} // 255, 'bottom pwm', 1, 255)),
        density_g_ml => _num($rs->{density_g_ml} // 1.0, 'density', 0.5, 3),
        price_per_l => _num($rs->{price_per_l} // 0, 'price', 0, 10000),
        currency => $rs->{currency} // 'EUR',
        volume_in_mm3 => 1,
        threads => _threads(),
        # elephant foot: the bottom layers' solid shrinks by this much (resin family "bottom": "xy_comp_mm")
        (defined $bottom->{xy_comp_mm} ? (bottom_xy_comp_mm => _num($bottom->{xy_comp_mm}, 'bottom xy compensation', 0, 0.5)) : ()),
        # hole compensation: enclosed holes up to max_d_mm grow by comp_mm in every layer (resin family "holes")
        (($fam->{holes} // {})->{comp_mm} ? (hole_comp_mm => _num($fam->{holes}{comp_mm}, 'hole compensation', 0, 0.3),
                                             hole_comp_max_d_mm => _num($fam->{holes}{max_d_mm} // 10, 'hole compensation max_d_mm', 1, 50)) : ()),
    );
    # adaptive lift (resin family "adaptive_lift"): off unless the family has it
    $p{adaptive_lift} = adaptive_lift($fam->{adaptive_lift}) if defined $fam->{adaptive_lift};
    # what the support, hollow and drain stages take from the resin (STLSlicer::Prepare)
    my %sup = %{ $rs->{supports} // {} };
    my $sm = $rs->{support_model} // {};
    $sup{cantilever_mm} //= _num($sm->{cantilever_max_mm}, 'cantilever limit', 0.5, 20) if defined $sm->{cantilever_max_mm};
    $sup{slope_deg} //= _num($sm->{overhang_min_deg}, 'shallowest overhang', 5, 80) if defined $sm->{overhang_min_deg};
    $p{supports} = \%sup if %sup;
    $p{hollow} = $rs->{hollow} if ref $rs->{hollow} eq 'HASH';
    $p{drains} = $rs->{drains} if ref $rs->{drains} eq 'HASH';
    # where the exposure comes from: 'printed ...' once a print confirmed it
    $p{exposure_source} = $L->{calibrated} // 'unknown';
    $p{datasheet} = $rs->{datasheet} if ref $rs->{datasheet} eq 'HASH';
    $p{hole_min_d_mm} = _num($sm->{hole_min_d_mm}, 'smallest open hole', 0.1, 10) if defined $sm->{hole_min_d_mm};
    $p{wall_min_mm} = _num($sm->{wall_min_mm}, 'smallest wall', 0.1, 5) if defined $sm->{wall_min_mm};
    return \%p;
}

# the resin maker's ranges (bottle label or TDS, for a monochrome LCD) against the
# settings in use: a list of warnings, empty when everything is inside
sub datasheet_warnings ($p) {
    my $d = $p->{datasheet} // return ();
    my @w;
    for ([exposure_s => 'exposure', $p->{exposure_s}], [bottom_exposure_s => 'bottom exposure', $p->{bottom_exposure_s}]) {
        my ($k, $what, $v) = @$_;
        my $r = $d->{$k};
        next unless ref $r eq 'ARRAY' && @$r == 2 && defined $v;
        push @w, sprintf('%s %s s is outside the resin maker\'s range %s-%s s (%s)', $what, $v, @$r, $d->{source} // 'datasheet')
            if $v < $r->[0] - 1e-9 || $v > $r->[1] + 1e-9;
    }
    push @w, sprintf('%d bottom layers, the resin maker says %d (%s)', $p->{bottom_layers}, $d->{bottom_layers}, $d->{source} // 'datasheet')
        if defined $d->{bottom_layers} && !ref $d->{bottom_layers} && defined $p->{bottom_layers} && $p->{bottom_layers} != $d->{bottom_layers};
    return @w;
}

# --- new profiles (M6): a base resin plus values from a datasheet ----------
# the keys the model may set, with their limits; families.<printer>.* paths
# are checked by params() for every printer and layer height afterwards
my %TOP = (name => 'text', resin => 'text', tds => 'text', source => 'text', currency => 'text',
           density_g_ml => [0.8, 2.5], price_per_l => [0, 1000],
           viscosity_mpas_25c => 'range', density_solid_g_ml => 'range', volumetric_shrinkage_pct => 'range',
           datasheet => 'hash', unconfirmed => 'list', hollow => 'hash', drains => 'hash', supports => 'hash', support_model => 'hash', families => 'hash');

sub _merge ($a, $b) {
    return $b unless ref $a eq 'HASH' && ref $b eq 'HASH';
    my %r = %$a;
    $r{$_} = _merge($a->{$_}, $b->{$_}) for keys %$b;
    return \%r;
}

# new_resin($id, base => ID, data => {...}, replace => 0) -> { path, profile, warnings, changed }
# the mechanical values of a resin's datasheet (stl-strength reads them): a number, or [low, high]
my %MECH = (tensile_mpa => [1, 200], elongation_pct => [0, 1000], flexural_modulus_mpa => [1, 20000]);
sub _datasheet_check ($ds) {
    for my $k (sort keys %MECH) {
        next unless exists $ds->{$k};
        my ($min, $max) = @{ $MECH{$k} };
        my $v = $ds->{$k};
        if (ref $v eq 'ARRAY') {
            die { reason => "datasheet.$k must be a number or [low, high]" } unless @$v == 2;
            my @r = map { _num($_, "datasheet.$k", $min, $max) } @$v;
            die { reason => "datasheet.$k: low ($r[0]) must not be above high ($r[1])" } if $r[0] > $r[1];
        } else {
            _num($v, "datasheet.$k", $min, $max);
        }
    }
}

sub new_resin ($self, $id, %o) {
    die { reason => "profile id must be a lower-case word (a-z 0-9 . _ -), such as 'elegoo-abs-like-grey'" } unless _id_ok($id);
    my $data = $o{data} // {};
    die { reason => 'data must be an object (the resin fields to set)' } unless ref $data eq 'HASH';
    my @bad = grep { !$TOP{$_} } sort keys %$data;
    die { reason => "unknown resin key '$bad[0]'", options => [sort keys %TOP] } if @bad;
    for my $k (sort keys %$data) {
        my $t = $TOP{$k}; my $v = $data->{$k};
        if ($t eq 'text') { die { reason => "$k must be text" } if ref $v || !defined $v; die { reason => "$k is too long" } if length $v > 300 }
        elsif ($t eq 'hash') { die { reason => "$k must be an object" } unless ref $v eq 'HASH' }
        elsif ($t eq 'list') { die { reason => "$k must be a list of texts" } unless ref $v eq 'ARRAY' && !grep { ref || !defined } @$v }
        elsif ($t eq 'range') { die { reason => "$k must be [low, high]" } unless ref $v eq 'ARRAY' && @$v == 2 && !grep { !defined || ref || !m/\A\d+(?:\.\d+)?\z/ } @$v }
        else { _num($v, $k, @$t) }
    }
    _datasheet_check($data->{datasheet}) if ref $data->{datasheet} eq 'HASH';
    my $existing = $self->path('resins', $id);
    die { reason => "resin profile '$id' exists ($existing); give replace to overwrite it, or another id", options => [$self->list('resins')] }
        if $existing && !$o{replace};
    my $base_id = $o{base} // 'default';
    my $base = $self->resin($base_id);
    my $new = _merge($base, $data);
    # exposures belong to a resin: a printer's layer table given in data replaces the base's,
    # and one taken from the base is marked as not printed with this resin
    for my $pr (sort keys %{ $new->{families} // {} }) {
        my $dl = (($data->{families} // {})->{$pr} // {})->{layers};
        if (ref $dl eq 'HASH') { $new->{families}{$pr}{layers} = JSON::PP->new->decode(JSON::PP->new->encode($dl)); next }
        for my $L (values %{ $new->{families}{$pr}{layers} // {} }) {
            $L->{calibrated} = "copied from resin '$base_id' (not printed with this resin)";
        }
    }
    # what the base's maker said and how the base printed belong to the base
    if (exists $data->{datasheet}) { $new->{datasheet} = $data->{datasheet} } else { delete $new->{datasheet} }
    delete $new->{calibration};
    $new->{id} = $id;
    $new->{derived_from} = $base_id;
    delete $new->{unconfirmed} unless exists $data->{unconfirmed};
    # every exposure the data set is from a datasheet until a print confirms it
    my @warn;
    for my $pr (sort keys %{ $data->{families} // {} }) {
        die { reason => "families.$pr: no printer profile '$pr'", options => [$self->list('printers')] } unless $self->path('printers', $pr);
        my $fam = $data->{families}{$pr};
        die { reason => "families.$pr must be an object" } unless ref $fam eq 'HASH';
        for my $h (sort keys %{ $fam->{layers} // {} }) {
            die { reason => "families.$pr.layers: '$h' is not a layer height in mm" } unless $h =~ m/\A0\.\d+\z/;
            my $L = $new->{families}{$pr}{layers}{$h};
            $L->{calibrated} = 'datasheet (not printed yet)' unless ($fam->{layers}{$h}{calibrated} // '') =~ m/\Aprinted/;
            push @warn, sprintf("exposure %s s for %s mm on %s is from the datasheet: print the calibration plate before relying on it", $L->{exposure_s} // '?', $h, $pr)
                unless $L->{calibrated} =~ m/\Aprinted/;
        }
    }
    push @warn, 'nothing but the name changed: the base settings are used' unless grep { $_ ne 'name' } keys %$data;
    # check it the way a job would use it: every printer and layer height
    for my $pr (sort keys %{ $new->{families} // {} }) {
        next unless $self->path('printers', $pr);
        for my $h (sort keys %{ $new->{families}{$pr}{layers} // {} }) {
            my $np = eval { $self->_params_with($pr, $new, $h) } or do {
                my $e = $@; die { reason => "the new profile does not work for $pr at $h mm: " . (ref $e ? $e->{reason} : $e) };
            };
            push @warn, map { "$pr at $h mm: $_" } datasheet_warnings($np);
        }
    }
    my $path = $self->save_resin($id, $new);
    return { id => $id, path => $path, base => $base_id, profile => $new, warnings => \@warn, changed => [sort keys %$data] };
}

# write a resin profile to the first profile folder (it then hides one of the same id further down the list)
sub save_resin ($self, $id, $obj) {
    die { reason => "profile id must be a lower-case word: '$id'" } unless _id_ok($id);
    my $dir = File::Spec->catdir($self->dir, 'resins');
    require File::Path; File::Path::make_path($dir) unless -d $dir;
    my $path = File::Spec->catfile($dir, "$id.json");
    open my $fh, '>:raw', "$path.tmp" or die { reason => "cannot write $path: $!" };
    print $fh JSON::PP->new->utf8->canonical->pretty->encode(STLSlicer::Text::chars($obj));
    close $fh or die { reason => "cannot write $path: $!" };
    rename "$path.tmp", $path or die { reason => "cannot write $path: $!" };
    return $path;
}

# params() for a resin object that is not on disk yet
sub _params_with ($self, $printer_id, $rs, $layer_mm) {
    no warnings 'redefine';
    local *resin = sub ($s, $id) { $rs };
    return $self->params($printer_id, $rs->{id}, $layer_mm);
}

1;
