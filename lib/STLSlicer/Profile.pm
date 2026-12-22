package STLSlicer::Profile;
# Printer and resin profiles (JSON) -> engine parameters, with validation.
use v5.36;
use JSON::PP ();
use File::Spec;
use File::Basename qw(dirname);

sub new ($class, %o) {
    my $dir = $o{dir} // $ENV{STL2GOO_PROFILES}
        // File::Spec->catdir(dirname(File::Spec->rel2abs(__FILE__)), File::Spec->updir, File::Spec->updir, 'profiles');
    return bless { dir => $dir }, $class;
}

sub dir ($self) { $self->{dir} }

sub _read ($self, $kind, $id) {
    die { reason => "profile id must be a lower-case word: '$id'", options => [$self->list($kind)] }
        unless $id =~ m/\A[a-z0-9][a-z0-9._-]{0,63}\z/;
    my $f = File::Spec->catfile($self->{dir}, $kind, "$id.json");
    open my $fh, '<:raw', $f or die { reason => "no $kind profile '$id'", options => [$self->list($kind)] };
    local $/; my $txt = <$fh>; close $fh;
    my $j = eval { JSON::PP->new->relaxed(0)->decode($txt) };
    die { reason => "$kind profile '$id' is not valid JSON: $@" } unless $j;
    return $j;
}

sub list ($self, $kind) {
    opendir my $dh, File::Spec->catdir($self->{dir}, $kind) or return ();
    return sort map { s/\.json\z//r } grep { m/\A[a-z0-9][a-z0-9._-]*\.json\z/ } readdir $dh;
}

sub printer ($self, $id) { $self->_read('printers', $id) }
sub resin   ($self, $id) { $self->_read('resins', $id) }

sub _num ($v, $what, $min, $max) {
    die { reason => "$what is missing" } unless defined $v;
    die { reason => "$what must be a number between $min and $max (got $v)" }
        unless $v =~ m/\A-?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?\z/ && $v >= $min && $v <= $max;
    return 0 + $v;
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
    );
    return \%p;
}

1;
