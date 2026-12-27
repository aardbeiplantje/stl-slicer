package STLSlicer::Job;
# Job directories for the aicli flow (PLAN.md §3.2, §8.2, M2):
#
#   inspect  parts -> <dir>/<name>/job.json, inspect.json, renders/
#   plan     job + choices -> plan.json (verified), report.html, plan_hash
#   export   job + plan_hash -> <name>.goo (only for a clean plan)
#   replay   job -> rebuild the .goo from plan.json and compare hashes
#
# Every input and decision is in job.json/plan.json, so a job can be rebuilt
# byte for byte. Refusals die with { reason, options }.
use v5.36;
use JSON::PP ();
use Digest::SHA ();
use File::Spec;
use File::Path qw(make_path);
use File::Basename qw(basename);
use POSIX qw(strftime);
use STLSlicer;
use STLSlicer::Plate;
use STLSlicer::Profile ();
use STLSlicer::Orient;
use STLSlicer::Mesh;
use STLSlicer::Text ();

our $JOB_VERSION = 1;
my $JSON = JSON::PP->new->utf8->canonical->pretty;
my $CANON = JSON::PP->new->utf8->canonical;

sub _refuse ($reason, $options = undef) { die { reason => $reason, (defined $options ? (options => $options) : ()) } }

# M11 flat or chamfer proposal (Prepare::flat_offer, chamfer_offer) for candidate $c; $this: for the orientation
# the plan has
our ($FLAT_ALT_TRY, $FLAT_ALT_MAX) = (6, 2);
sub _by_score_with { $a->{score_with} <=> $b->{score_with} || ($a->{removed_ml} // $a->{added_ml}) <=> ($b->{removed_ml} // $b->{added_ml}) || $a->{id} cmp $b->{id} }
sub _change_prop ($kind, $c, $o, $this) {
    my ($why, %k);
    if ($kind eq 'flat') {
        $why = sprintf('a %.1f mm flat at the bottom gives a base of %.0f mm2 instead of %.0f and it prints with no supports; it removes %.2f ml (%.1f%%) and the part is %.2f mm lower',
                       $o->{flat_mm}, $o->{base_mm2}{after}, $o->{base_mm2}{before}, $o->{removed_ml}, $o->{removed_pct}, $o->{flat_mm});
        %k = (flat_mm => $o->{flat_mm}, removed_ml => $o->{removed_ml}, removed_pct => $o->{removed_pct}, base_mm2 => $o->{base_mm2}, height_mm => $o->{height_mm});
    } else {
        $why = sprintf('%d chamfer(s) at 45 deg under flat overhangs (up to %.1f mm deep) make it print with no supports: the longest overhang goes from %.1f to %.1f mm; they add %.2f ml (%.1f%%)',
                       $o->{pieces}, $o->{max_depth_mm}, $o->{cantilever_mm}{before} // 0, $o->{cantilever_mm}{after}, $o->{added_ml}, $o->{added_pct});
        %k = (pieces => $o->{pieces}, added_ml => $o->{added_ml}, added_pct => $o->{added_pct}, max_depth_mm => $o->{max_depth_mm},
              cantilever_mm => $o->{cantilever_mm}, left => $o->{left});
    }
    $why = sprintf('in orientation %s (%s, score %s with the change, %s as it is), %s', $c->{id}, $c->{label}, $o->{score}, $c->{score}, $why) unless $this;
    return { id => "$kind-$c->{id}", kind => $kind, orient => $c->{id}, ($this ? (this_orient => 1) : ()), %k,
             score_without => $c->{score}, score_with => $o->{score}, why => $why };
}

sub _sha256_file ($path) {
    open my $fh, '<:raw', $path or _refuse("cannot read '$path': $!");
    my $d = Digest::SHA->new(256); $d->addfile($fh); return $d->hexdigest;
}
sub _write_json ($path, $obj) {
    open my $fh, '>:raw', "$path.tmp" or die "cannot write $path: $!\n";
    print $fh $JSON->encode(STLSlicer::Text::chars($obj)); close $fh or die "cannot write $path: $!\n";
    rename "$path.tmp", $path or die "cannot rename $path: $!\n";
}
sub _read_json ($path) {
    open my $fh, '<:raw', $path or _refuse("cannot read '$path': $!");
    local $/; my $j = eval { STLSlicer::Text::bytes(JSON::PP->new->utf8->decode(<$fh>)) };
    _refuse("'$path' is not valid JSON") unless $j;
    return $j;
}
sub _name_ok ($n) { defined $n && $n =~ m/\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/ && $n !~ m/\.\./ }
sub _default_name ($stl) {
    my $n = basename($stl) =~ s/\.stl\z//ir;
    $n =~ s/[^A-Za-z0-9._-]+/_/g; $n =~ s/\A[._-]+//; $n = substr($n, 0, 48);
    return length $n ? $n : 'job';
}
sub _created ($o) {
    return $o->{created} if defined $o->{created};
    my $t = defined $ENV{SOURCE_DATE_EPOCH} && $ENV{SOURCE_DATE_EPOCH} =~ m/\A\d+\z/ ? $ENV{SOURCE_DATE_EPOCH} : time;
    return strftime('%Y-%m-%dT%H:%M:%SZ', gmtime($t));
}
# a stage line on stderr when asked (--progress): the tool runner can show how far a long step is
sub _progress ($o, $fmt, @a) { printf STDERR "progress: $fmt\n", @a if $o->{progress} }

sub job_dir ($dir, $name) { File::Spec->catdir($dir, $name) }

# --- inspect --------------------------------------------------------------
# inspect(parts => [ {stl, copies, name} ], name, dir, printer, resin, layer, params => \%engine_params, top => N)
sub inspect (%o) {
    my $parts = $o{parts} or _refuse("no parts given");
    _refuse("no parts given") unless @$parts;
    my $name = $o{name} // _default_name($parts->[0]{stl});
    _refuse("job name '$name' must be 1-64 letters, digits, '.', '_' or '-'") unless _name_ok($name);
    my $p = $o{params};
    for my $i (0 .. $#$parts) {
        _refuse("part $i: the stl file name is not valid UTF-8", ['rename the file to a UTF-8 name']) if defined $parts->[$i]{stl} && !STLSlicer::Text::valid($parts->[$i]{stl});
    }
    my $jd = job_dir($o{dir}, $name);
    make_path("$jd/renders");
    my (@pj, %seen, @summary);
    my %allowed = map { $_ => 1 } qw(stl copies name scale);
    for my $i (0 .. $#$parts) {
        my $pt = $parts->[$i];
        my @bad = grep { !$allowed{$_} } sort keys %$pt;
        _refuse("part $i: unknown key '$bad[0]' (orientation and placement are chosen in the plan step)", [sort keys %allowed]) if @bad;
        _refuse("part $i: stl file '" . ($pt->{stl} // '') . "' does not exist or is not readable") unless defined $pt->{stl} && -f $pt->{stl} && -r _;
        my $copies = $pt->{copies} // 1;
        _refuse("part $i: copies must be a whole number from 1 to 100") unless $copies =~ m/\A[0-9]+\z/ && $copies >= 1 && $copies <= 100;
        my $abs = File::Spec->rel2abs($pt->{stl});
        # the mesh check (§5.1): a repaired copy in the job dir when a repair changes the print, else the file as given
        my $fix = "$jd/part$i.stl";
        _progress(\%o, 'part %d/%d: mesh check', $i + 1, scalar @$parts);
        my $mc = eval { STLSlicer::Mesh::check($abs, scale => $pt->{scale} // 1, out => $fix) };
        _refuse("part $i: " . (ref $@ ? $@->{reason} : "cannot read the mesh: $@")) unless $mc;
        unlink $fix if !$mc->{changed} && -e $fix;
        my $use = $mc->{changed} ? File::Spec->rel2abs($fix) : $abs;
        my $hint = defined $pt->{scale} ? undef : STLSlicer::Mesh::units_hint($mc->{size_mm}, $p);
        push @pj, { stl => $use, sha256 => _sha256_file($use), copies => 0 + $copies, (defined $pt->{name} ? (name => "$pt->{name}") : ()),
                    ($mc->{changed} ? (source => { stl => $abs, sha256 => _sha256_file($abs) }) : ()),
                    (defined $pt->{scale} && $pt->{scale} != 1 ? (scale => 0 + $pt->{scale}) : ()),
                    mesh => { repaired => $mc->{repaired}, problems => $mc->{problems}, counts => $mc->{counts}, ($hint ? (units => $hint) : ()) } };
    }
    for my $i (0 .. $#pj) {
        my $pt = $pj[$i];
        my $mi = STLSlicer::mesh_info($pt->{stl});
        _progress(\%o, 'part %d/%d: orientation', $i + 1, scalar @pj);
        my $an = STLSlicer::Orient::analyse($pt->{stl}, $p);
        my @top = @{ $an->{candidates} }[0 .. ($#{ $an->{candidates} } < ($o{top} // 5) - 1 ? $#{ $an->{candidates} } : ($o{top} // 5) - 1)];
        # always include the best printable-now candidate and "as given"
        for my $want (grep { defined } $an->{best_printable_now}, 'c0') {
            push @top, grep { $_->{id} eq $want } @{ $an->{candidates} } unless grep { $_->{id} eq $want } @top;
        }
        my $r = STLSlicer::Orient::renders($pt->{stl}, \@top, "$jd/renders", 320);
        my %rel = map { $_ => "renders/" . basename($r->{$_}) } keys %$r;
        rename "$jd/$rel{$_}", "$jd/renders/part${i}_$_.png" or die "rename: $!\n" for sort keys %rel;
        %rel = map { $_ => "renders/part${i}_$_.png" } keys %rel;
        push @summary, {
            part => $i, stl => $pt->{stl}, (defined $pt->{name} ? (name => $pt->{name}) : ()), copies => $pt->{copies},
            ($pt->{source} ? (source_stl => $pt->{source}{stl}) : ()), ($pt->{scale} ? (scale => $pt->{scale}) : ()), mesh => $pt->{mesh},
            triangles => $mi->{triangles}, size_mm => [map { 0 + sprintf('%.2f', $mi->{max}[$_] - $mi->{min}[$_]) } 0 .. 2],
            volume_ml => 0 + sprintf('%.2f', $mi->{volume_mm3} / 1000),
            best => $an->{best}, best_printable_now => $an->{best_printable_now}, cell_mm => 0 + sprintf('%.2f', $an->{cell_mm}),
            candidates => [map { my $c = $_; {
                id => $c->{id}, label => $c->{label}, rotate => $c->{rotate}, down => $c->{down}, score => $c->{score},
                printable_now => $c->{printable_now} ? JSON::PP::true : JSON::PP::false,
                hours => $c->{hours}, risks => $c->{risks}, render => $rel{ $c->{id} },
                metrics => $c->{metrics} } } @top],
        };
    }
    my $job = { version => $JOB_VERSION, engine => $STLSlicer::VERSION, name => $name, created => _created(\%o),
                printer => $o{printer}, resin => $o{resin}, layer_mm => $p->{layer_mm}, parts => \@pj };
    _write_json("$jd/job.json", $job);
    my $ins = { job => $name, parts => \@summary };
    _write_json("$jd/inspect.json", $ins);
    return { job => $jd, name => $name, parts => \@summary, files => [map { my $s = $_; map { "$jd/$_->{render}" } @{ $s->{candidates} } } @summary] };
}

sub load_job ($jd) {
    _refuse("job directory '$jd' does not exist") unless -d $jd;
    my $job = _read_json("$jd/job.json");
    _refuse("job.json version $job->{version} is not supported (want $JOB_VERSION)") unless ($job->{version} // 0) == $JOB_VERSION;
    for my $i (0 .. $#{ $job->{parts} }) {
        my $pt = $job->{parts}[$i];
        _refuse("part $i: stl file '$pt->{stl}' is gone; run inspect again") unless -f $pt->{stl};
        _refuse("part $i: '$pt->{stl}' changed since inspect (sha256 differs); run inspect again") unless _sha256_file($pt->{stl}) eq $pt->{sha256};
    }
    return $job;
}

# --- plan -------------------------------------------------------------------
# choices: { parts => [ { orient => 'auto'|'cN', cosmetic => [...], at => [x,y] } ],
#            supports => 'none'|'auto'|'presupported', hollow => 'no'|'auto'|'yes',
#            gap_mm => N, notes => "model's rationale" }
my %CHOICE_KEYS = map { $_ => 1 } qw(parts supports hollow lattice gap_mm notes);
my %PART_CHOICE = map { $_ => 1 } qw(orient cosmetic at design accept);

sub plan_hash ($plan) {
    my %h = %$plan; delete $h{plan_hash};
    return substr(Digest::SHA::sha256_hex($CANON->encode(\%h)), 0, 16);
}

# a cosmetic side that leans (layer steps show on it) and a thinner layer the resin has a calibrated exposure for:
# say so, with the print time at that layer (same layer count ratio, that layer's seconds per layer)
sub _leans ($a) { ($a > 10 && $a < 80) || $a > 100 }
sub layer_advice ($job, $p, $vparts, $hours) {
    my %sides;
    for my $v (@$vparts) { $sides{$_} = 1 for grep { _leans($v->{cosmetic_tilt}{$_}) } keys %{ $v->{cosmetic_tilt} // {} } }
    return undef unless %sides && $job->{printer} && $job->{resin};
    my $prof = eval { STLSlicer::Profile->new } or return undef;
    my $fam = eval { $prof->resin($job->{resin})->{families}{ $job->{printer} } } or return undef;
    my ($thin) = sort { $a <=> $b } grep { $_ < $job->{layer_mm} - 1e-6 } map { 0 + $_ } keys %{ $fam->{layers} // {} };
    return undef unless defined $thin;
    my $pt = eval { $prof->params($job->{printer}, $job->{resin}, $thin) } or return undef;
    my $h = $hours * ($job->{layer_mm} / $thin) * STLSlicer::Orient::_seconds_per_layer($pt) / STLSlicer::Orient::_seconds_per_layer($p);
    return { layer_mm => $thin, hours => 0 + sprintf('%.1f', $h), sides => [sort keys %sides],
             why => sprintf('cosmetic side(s) %s lean, so layer lines show as steps there; %s mm layers make them finer (about %.1f h instead of %.1f h); inspect again with --layer %s',
                            join(', ', sort keys %sides), $thin, $h, $hours, $thin) };
}

sub plan (%o) {
    my $jd = $o{job} or _refuse("job is required");
    my $job = load_job($jd);
    my $p = $o{params};
    my $ch = $o{choices} // {};
    _refuse("choices must be an object") unless ref $ch eq 'HASH';
    my @bad = grep { !$CHOICE_KEYS{$_} } sort keys %$ch;
    _refuse("unknown plan key '$bad[0]'", [sort keys %CHOICE_KEYS]) if @bad;
    my $supports = $ch->{supports} // 'auto';
    _refuse("supports must be auto, none or presupported", [qw(auto none presupported)]) unless $supports =~ m/\A(?:auto|none|presupported)\z/;
    my $hollow = $ch->{hollow} // 'auto';
    _refuse("hollow must be auto, yes or no", [qw(auto yes no)]) unless $hollow =~ m/\A(?:auto|yes|no)\z/;
    my $lattice = $ch->{lattice} // 'auto';
    _refuse("lattice must be auto, yes or no", [qw(auto yes no)]) unless $lattice =~ m/\A(?:auto|yes|no)\z/;
    my $pc = $ch->{parts} // [];
    _refuse("parts must be a list with one entry per part (" . scalar(@{ $job->{parts} }) . ")") unless ref $pc eq 'ARRAY' && @$pc <= @{ $job->{parts} };
    my @parts;
    for my $i (0 .. $#{ $job->{parts} }) {
        my $c = $pc->[$i] // {};
        _refuse("part $i: choice must be an object") unless ref $c eq 'HASH';
        my @b = grep { !$PART_CHOICE{$_} } sort keys %$c;
        _refuse("part $i: unknown key '$b[0]'", [sort keys %PART_CHOICE]) if @b;
        my $jp = $job->{parts}[$i];
        # M11: a downloaded model is the designer's work and is never changed; for the user's own design the plan
        # may propose changes, which apply only when accepted by id
        my $design = $c->{design} // 'downloaded';
        _refuse("part $i: design must be downloaded or own", [qw(downloaded own)]) unless $design =~ m/\A(?:downloaded|own)\z/;
        my $acc = $c->{accept} // [];
        _refuse("part $i: accept must be a list of proposal ids") unless ref $acc eq 'ARRAY' && !grep { !defined || ref } @$acc;
        _refuse("part $i: proposals change the model, so they are only made for design 'own' (this part is '$design')", [qw(own)])
            if @$acc && $design ne 'own';
        push @parts, { stl => $jp->{stl}, copies => $jp->{copies}, (defined $jp->{name} ? (name => $jp->{name}) : ()),
                       orient => $c->{orient} // 'auto', (defined $c->{cosmetic} ? (cosmetic => $c->{cosmetic}) : ()),
                       (defined $c->{at} ? (at => $c->{at}) : ()), design => $design, accept => [map { "$_" } @$acc] };
    }
    # orientation per part first, then supports where it needs them (M4), then the plate
    my (%an, @chosen, @sup, @offers, @skips, @props);
    for my $i (0 .. $#parts) {
        my $pt = $parts[$i];
        _progress(\%o, 'part %d/%d: orientation', $i + 1, scalar @parts);
        my $a = $an{ $pt->{stl} } //= STLSlicer::Orient::analyse($pt->{stl}, $p);
        my $want = delete $pt->{orient};
        my $cos = delete $pt->{cosmetic};
        my $design = delete $pt->{design};
        my $accept = delete $pt->{accept};
        # an accepted flat for another orientation (re-ranked with the change) chooses that orientation
        for my $id (@$accept) {
            next unless $id =~ m/\A(?:flat|chamfer)-(\w+)\z/ && $want ne $1;
            _refuse("part $i: proposal '$id' is for orientation $1, but orient '$want' was chosen", [$1]) unless $want eq 'auto';
            $want = $1;
        }
        # auto with supports auto: when supports cannot fix the chosen orientation, try the next one that keeps the
        # cosmetic sides up; when none is fixed, plan the first one again (its problem is then reported)
        my (%skip, @skipped, $final);
        AUTO: {
        my $j;
        # with presupported models, "auto" may pick a candidate that "needs supports" (they are in the mesh)
        if ($supports eq 'presupported' && $want eq 'auto') {
            my $cd = eval { STLSlicer::Orient::cosmetic_dirs($cos) } // [];
            ($j) = grep { !$_->{flags}{needs_drains} && !STLSlicer::Orient::cosmetic_down($_, $cd) } @{ $a->{candidates} };
        }
        $j //= eval { STLSlicer::Orient::pick($a, $want, cosmetic => $cos, supports => $supports eq 'auto', skip => \%skip) };
        if (!$j && @skipped) {
            # none was better: plan the first one that supports fixed (tips on a cosmetic side), else the first tried
            my ($back) = (grep({ $_->{clean} } @skipped), $skipped[0]);
            ($j) = grep { $_->{id} eq $back->{orient} } @{ $a->{candidates} }; $final = 1; @skipped = ();
        }
        if (!$j) { my $e = $@; die(ref $e ? { %$e, reason => "part $i: $e->{reason}" } : $e) }
        $chosen[$i] = $j;
        $parts[$i]{cosmetic_sides} = $cos if defined $cos;
        # hollowing is always offered; 'auto' takes it when it saves enough
        require STLSlicer::Prepare;
        my $offer = STLSlicer::Prepare::hollow_offer($pt->{stl}, $j, $p);
        my $do_hollow = $hollow eq 'yes' ? ($offer->{cavities} > 0) : $hollow eq 'auto' ? $offer->{worth} : 0;
        $offer->{chosen} = $do_hollow ? 1 : 0;
        $offer->{why} = $hollow eq 'no' ? 'hollow: no was chosen'
            : !$offer->{cavities} ? "the part is too thin to hollow with $offer->{wall_mm} mm walls"
            : $hollow eq 'yes' ? 'hollow: yes was chosen'
            : $do_hollow ? sprintf('it saves %.1f ml (at least %d ml and a quarter of the resin)', $offer->{cavity_ml}, $STLSlicer::Prepare::HOLLOW_MIN_ML)
            : sprintf('it would save only %.1f ml (auto hollows from %d ml and a quarter of the resin)', $offer->{cavity_ml}, $STLSlicer::Prepare::HOLLOW_MIN_ML);
        $offers[$i] = $offer;
        # proposals for the user's own design (M11), for this orientation
        my @pr;
        if ($design eq 'own' && ($j->{metrics}{max_cup_mm2} // 0) >= $STLSlicer::Prepare::CUP_MIN_MM2) {
            my $v = STLSlicer::Prepare::cup_vents($pt->{stl}, $j, $p, $cos);
            push @pr, { id => 'vent', kind => 'vent', holes => $v->{holes}, cups => $v->{cups},
                        max_cup_mm2 => { before => $j->{metrics}{max_cup_mm2}, after => $v->{max_cup_mm2} },
                        why => sprintf('a suction cup of up to %.0f mm2 is pulled at every peel; %d hole(s) of %.1f mm at its floor let resin in, which leaves %.0f mm2',
                                       $j->{metrics}{max_cup_mm2}, scalar @{ $v->{holes} }, ($v->{holes}[0] // {})->{d_mm} // 0, $v->{max_cup_mm2}) }
                if @{ $v->{holes} };
        }
        if ($design eq 'own') {
            # a flat to stand on, for this orientation; and when this one needs supports that a flat does not fix, the other candidates
            # (cosmetic sides up) that a flat makes printable as they are, best score first
            my $fo = STLSlicer::Prepare::flat_offer($pt->{stl}, $j, $p);
            push @pr, _change_prop('flat', $j, $fo, 1) if $fo;
            my $co = STLSlicer::Prepare::chamfer_offer($pt->{stl}, $j, $p);
            push @pr, _change_prop('chamfer', $j, $co, 1) if $co;
            if (!$j->{printable_now} && !$fo && !$co) {
                my $cd = eval { STLSlicer::Orient::cosmetic_dirs($cos) } // [];
                # those held back only by their base first (what a flat fixes), then the others, each by score
                my @c = grep { $_->{id} ne $j->{id} && !$_->{printable_now} && !$_->{flags}{needs_drains} && !STLSlicer::Orient::cosmetic_down($_, $cd) } @{ $a->{candidates} };
                @c = ((grep { !$_->{flags}{needs_supports} } @c), (grep { $_->{flags}{needs_supports} } @c));
                my @alt;
                for my $c (@c[0 .. ($#c < $FLAT_ALT_TRY - 1 ? $#c : $FLAT_ALT_TRY - 1)]) {
                    if (my $o = STLSlicer::Prepare::flat_offer($pt->{stl}, $c, $p)) { push @alt, _change_prop('flat', $c, $o, 0); next }
                    my $o = STLSlicer::Prepare::chamfer_offer($pt->{stl}, $c, $p) or next;
                    push @alt, _change_prop('chamfer', $c, $o, 0);
                }
                @alt = sort _by_score_with @alt;
                push @pr, @alt[0 .. ($#alt < $FLAT_ALT_MAX - 1 ? $#alt : $FLAT_ALT_MAX - 1)];
            }
        }
        $props[$i] = { design => $design, proposals => \@pr, accept => $accept };
        my %ok = map { ($_->{id} => 1) } @pr;
        my @bad = grep { !$ok{$_} } @$accept;
        _refuse("part $i: no proposal '$bad[0]' for this orientation" . (@pr ? '' : ' (none is made)'), [map { $_->{id} } @pr]) if @bad;
        my %acc = map { ($_ => 1) } @$accept;
        my $out = "$jd/prepared_part$i.stl";
        _progress(\%o, 'part %d/%d: %s (%s)', $i + 1, scalar @parts, $do_hollow ? 'hollowing and supports' : 'supports', $j->{id});
        my $s = STLSlicer::Prepare::part($pt->{stl}, $j, $p, $out, hollow => $do_hollow, supports => $supports, cosmetic => $cos, lattice => $lattice,
                                         vent_cups => $acc{vent} ? 1 : 0, ($acc{"flat-$j->{id}"} ? (flat_mm => (grep { $_->{id} eq "flat-$j->{id}" } @pr)[0]{flat_mm}) : ()),
                                         chamfer => $acc{"chamfer-$j->{id}"} ? 1 : 0);
        if ($s) {
            $s->{stl_sha256} = _sha256_file($out);
            $sup[$i] = $s;
            $skips[$i] = [@skipped];
            my $ct = $s->{supports} && $s->{supports}{cosmetic_tips};
            # auto: supports did not fix this orientation, or put tips on a cosmetic side, so try the next one
            # that keeps the cosmetic sides up
            if ($want eq 'auto' && $supports eq 'auto' && !$final && (!$s->{clean} || $ct)) {
                $skip{ $j->{id} } = 1;
                push @skipped, { orient => $j->{id}, label => $j->{label}, clean => $s->{clean},
                                 left => [(map { s/_/ /gr } grep { $s->{check}{flags}{$_} } qw(needs_supports needs_drains weak_base)),
                                          ($s->{clean} && $ct ? map { "$ct->{$_} tip(s) on cosmetic side $_" } sort keys %$ct : ())] };
                redo AUTO;
            }
            if ($s->{clean}) { $pt->{stl} = $out; $pt->{rotate} = [0, 0, 0]; next }
        } else { unlink $out }
        $pt->{rotate} = $j->{rotate};
        }
    }
    # designed openings narrower than the resin keeps open (on the source part as oriented)
    _progress(\%o, 'openings and thin walls');
    require STLSlicer::Openings;
    my ($hole_lim) = STLSlicer::Openings::limit($p);
    my @open = map { my $j = $chosen[$_];
        STLSlicer::Openings::find($job->{parts}[$_]{stl}, (grep({ $_ != 0 } @{ $j->{rotate} }) ? STLSlicer::Plate::rotation_matrix($j->{rotate}) : undef), $hole_lim)
    } 0 .. $#parts;
    # walls thinner than the resin's smallest wall (same frame); a part used twice is measured once
    require STLSlicer::Walls;
    my ($wall_lim) = STLSlicer::Walls::limit($p);
    my %wseen;
    my @walls = map { my $j = $chosen[$_]; my $stl = $job->{parts}[$_]{stl};
        $wseen{"$stl @{ $j->{rotate} }"} //= STLSlicer::Walls::find($stl, (grep({ $_ != 0 } @{ $j->{rotate} }) ? STLSlicer::Plate::rotation_matrix($j->{rotate}) : undef), $wall_lim)
    } 0 .. $#parts;
    my @cos_sides = map { delete $_->{cosmetic_sides} } @parts;
    my $inst = STLSlicer::Plate::plan($p, \@parts, gap_mm => $ch->{gap_mm},
        info => sub ($stl, $rot) { STLSlicer::mesh_info($stl, $rot) },
        footprint => sub ($stl, $rot, $cell) { STLSlicer::mesh_footprint($stl, $rot, $cell) });

    # verify: every placed part as oriented (and supported)
    my (@vparts, @problems, @risks);
    my $load = 0;
    my $hours = 0;
    for my $k (0 .. $#$inst) {
        my $in = $inst->[$k];
        my $i = $in->{part};
        my $j = $chosen[$i];
        my $s = $sup[$i];
        my $label = "part $i" . ($in->{copy} > 1 ? " copy $in->{copy}" : '');
        _progress(\%o, 'verify %d/%d', $k + 1, scalar @$inst);
        my $use = ($s && $s->{clean}) ? $s->{check} : $j;     # flags, risks and hours of what is printed
        $load += $use->{metrics}{peak_load_mm2};
        $hours = $use->{hours} if $use->{hours} > $hours;
        if ($s && !$s->{clean}) {
            my @left = grep { $s->{check}{flags}{$_} } qw(needs_supports needs_drains weak_base);
            my @did = (($s->{supports} ? 'supports' : ()), ($s->{hollow} ? 'hollowing' : ()), ($s->{drains} ? 'drain holes' : ()));
            push @problems, "$label: " . join(' and ', @did) . " in orientation $j->{id} did not fix it (" . join(', ', map { s/_/ /gr } @left) . ")"
                . ($supports eq 'auto' ? '; choose another orientation' : "; supports '$supports' was chosen");
        } elsif (!$s) {
            if (($j->{flags}{needs_supports} || $j->{flags}{weak_base}) && $supports eq 'none') {
                push @problems, "$label needs supports in orientation $j->{id}; supports 'none' was chosen";
            }
        }
        unless ($in->{copy} > 1) {
            push @risks, map { "part $i: $_" } @{ $use->{risks} };
            my $mesh = $job->{parts}[$i]{mesh} // {};
            push @risks, map { "part $i: mesh: $_" } @{ $mesh->{problems} // [] };
            push @risks, "part $i: units: $mesh->{units}{why}" if $mesh->{units};
            push @risks, STLSlicer::Openings::risk("part $i", $open[$i], STLSlicer::Openings::limit($p));
            push @risks, STLSlicer::Walls::risk("part $i", $walls[$i], STLSlicer::Walls::limit($p));
            push @risks, sprintf("part %d: %d support(s) stand on the part itself and leave marks there", $i, $s->{supports}{on_part})
                if $s && $s->{clean} && $s->{supports} && $s->{supports}{on_part};
            if ($s && $s->{clean} && $s->{supports} && (my $ct = $s->{supports}{contacts})) {
                push @risks, sprintf("part %d: %d support tip(s) found no underside within a grid cell on the exact mesh; they may end in air", $i, $ct->{no_contact}) if $ct->{no_contact};
                push @risks, sprintf("part %d: %d support(s) pass through the part on their way down; they fuse into it there", $i, $ct->{through_part}) if $ct->{through_part};
                push @risks, sprintf("part %d: %d support(s) come within %.1f mm of the part away from their tip (base or shaft); they fuse to it there and leave a scar", $i, $ct->{touch_part}, 0.3) if $ct->{touch_part};
            }
            if ($s && $s->{clean} && $s->{drains}) {
                push @risks, sprintf("part %d: a drain hole at z %.1f mm goes through cosmetic side %s (no other way out)", $i, $_->{at}[2], $_->{cosmetic})
                    for grep { defined $_->{cosmetic} } @{ $s->{drains}{holes} };
            }
            if ($s && $s->{clean} && $s->{supports} && (my $cs = $s->{supports}{cosmetic_tips})) {
                push @risks, sprintf("part %d: %d support tip(s) touch cosmetic side %s; each leaves a small mark there", $i, $cs->{$_}, $_) for sort keys %$cs;
            }
        }
        push @vparts, { part => $i, copy => $in->{copy}, stl => $in->{stl}, (defined $in->{name} ? (name => $in->{name}) : ()),
                        orient => $j->{id}, label => $j->{label}, rotate => $in->{rotate}, at => [map { 0 + sprintf('%.4f', $_) } @{ $in->{at} }],
                        z_mm => $in->{z_mm}, size_mm => [map { 0 + sprintf('%.3f', $_) } @{ $in->{size} }],
                        score => $j->{score}, flags => $j->{flags}, metrics => $j->{metrics},
                        cosmetic => $cos_sides[$i] // [],
                        ($props[$i]{design} eq 'own' ? (design => 'own', proposals => $props[$i]{proposals}, accepted => $props[$i]{accept}) : ()),
                        ($cos_sides[$i] && @{ $cos_sides[$i] } ? (cosmetic_tilt => STLSlicer::Orient::cosmetic_tilts($j, $cos_sides[$i])) : ()),
                        hollow_offer => $offers[$i],
                        (@{ ($job->{parts}[$i]{mesh} // {})->{repaired} // [] } ? (mesh_repaired => $job->{parts}[$i]{mesh}{repaired}) : ()),
                        small_openings => $open[$i],
                        thin_walls => $walls[$i]{regions},
                        ($skips[$i] && @{ $skips[$i] } ? (orient_skipped => $skips[$i]) : ()),
                        ($s && $s->{clean} ? (prepared => { stl_sha256 => $s->{stl_sha256}, tried => $s->{tried}, check => $s->{check}, resin_ml => $s->{resin_ml},
                                                            ($s->{flat} ? (flat => $s->{flat}) : ()), ($s->{chamfer} ? (chamfer => $s->{chamfer}) : ()) },
                                              ($s->{supports} ? (supports => $s->{supports}) : ()), ($s->{hollow} ? (hollow => $s->{hollow}) : ()),
                                              ($s->{drains} ? (drains => $s->{drains}) : ()), cuts => $s->{cuts},
                                              ($s->{lattice_offer} ? (lattice_offer => $s->{lattice_offer}) : ()),
                                              rotate_source => $j->{rotate}, source_stl => $job->{parts}[$i]{stl}) : ()) };
    }
    my %u; @problems = grep { !$u{$_}++ } @problems;
    push @risks, sprintf("plate: up to %.0f mm2 pulled at one peel if the parts' peaks coincide (sum of per-part peaks)", $load) if @$inst > 1;
    push @risks, sprintf("resin: the exposure %.2f s at %s mm is '%s', not a printed result: print the calibration plate first or expect failed layers",
                         $p->{exposure_s}, $job->{layer_mm}, $p->{exposure_source})
        unless ($p->{exposure_source} // '') =~ m/\Aprinted/;
    push @risks, map { "resin: $_" } STLSlicer::Profile::datasheet_warnings($p);
    my $advice = layer_advice($job, $p, \@vparts, $hours);
    my $plan = {
        job => $job->{name}, engine => $STLSlicer::VERSION, created => $job->{created},
        printer => $job->{printer}, resin => $job->{resin}, layer_mm => $job->{layer_mm},
        ($p->{bottom_xy_comp_mm} ? (bottom_xy_comp_mm => $p->{bottom_xy_comp_mm}) : ()),
        ($p->{hole_comp_mm} ? (hole_comp => { mm => $p->{hole_comp_mm}, max_d_mm => $p->{hole_comp_max_d_mm} }) : ()),
        ($p->{adaptive_lift} ? (adaptive_lift => $p->{adaptive_lift}) : ()),
        inputs => [map { { stl => $_->{stl}, sha256 => $_->{sha256} } } @{ $job->{parts} }],
        supports => $supports, hollow => $hollow, ($lattice ne 'auto' ? (lattice => $lattice) : ()), gap_mm => 0 + ($ch->{gap_mm} // STLSlicer::Plate::default_gap_mm()),
        placed => \@vparts,
        verify => { clean => @problems ? JSON::PP::false : JSON::PP::true, problems => \@problems, risks => \@risks },
        notes => defined $ch->{notes} ? "$ch->{notes}" : '',
        hours => 0 + sprintf('%.2f', $hours),
        ($advice ? (layer_advice => $advice) : ()),
    };
    $plan->{plan_hash} = plan_hash($plan);
    _write_json("$jd/plan.json", $plan);
    # chosen orientation renders for the report
    my %done;
    for my $v (@vparts) {
        next if $done{ $v->{part} }++;
        my $rgb = STLSlicer::render_rgb($v->{stl}, (grep({ $_ != 0 } @{ $v->{rotate} }) ? STLSlicer::Plate::rotation_matrix($v->{rotate}) : undef), 320, 320);
        STLSlicer::Orient::write_png("$jd/renders/plan_part$v->{part}.png", 320, 320, $rgb);
    }
    require STLSlicer::Report;
    STLSlicer::Report::write("$jd/report.html", $job, $plan, $jd);
    return { job => $jd, plan_hash => $plan->{plan_hash}, clean => $plan->{verify}{clean}, problems => \@problems, risks => \@risks,
             placed => \@vparts, report => "$jd/report.html", hours => $plan->{hours} };
}

# --- export -----------------------------------------------------------------
sub export (%o) {
    my $jd = $o{job} or _refuse("job is required");
    my $job = load_job($jd);
    my $plan = _read_json("$jd/plan.json");
    my $want = $o{plan_hash} // _refuse("plan_hash is required (from the plan step)");
    _refuse("plan.json was changed after planning (its hash does not match); run plan again") unless plan_hash($plan) eq $plan->{plan_hash};
    _refuse("plan_hash '$want' is not the current plan ($plan->{plan_hash}); review the current report or plan again") unless $want eq $plan->{plan_hash};
    _refuse("the plan did not verify clean: " . join('; ', @{ $plan->{verify}{problems} }), $plan->{verify}{problems}) unless $plan->{verify}{clean};
    for my $i (0 .. $#{ $plan->{inputs} }) {
        _refuse("part $i changed since the plan; plan again") unless $plan->{inputs}[$i]{sha256} eq $job->{parts}[$i]{sha256};
    }
    for my $v (@{ $plan->{placed} }) {
        next unless $v->{prepared};
        _refuse("part $v->{part}: the prepared part file '$v->{stl}' is gone or changed since the plan; plan again")
            unless -f $v->{stl} && _sha256_file($v->{stl}) eq $v->{prepared}{stl_sha256};
    }
    my $p = { %{ $o{params} } };
    $p->{created} = $plan->{created};
    # the lift as planned (replay rebuilds it even if the profile changed since)
    if ($plan->{adaptive_lift}) { $p->{adaptive_lift} = $plan->{adaptive_lift} } else { delete $p->{adaptive_lift} }
    # and the compensations as planned
    if ($plan->{bottom_xy_comp_mm}) { $p->{bottom_xy_comp_mm} = $plan->{bottom_xy_comp_mm} } else { delete $p->{bottom_xy_comp_mm} }
    if ($plan->{hole_comp}) { @$p{qw(hole_comp_mm hole_comp_max_d_mm)} = @{ $plan->{hole_comp} }{qw(mm max_d_mm)} } else { delete @$p{qw(hole_comp_mm hole_comp_max_d_mm)} }
    my $out = $o{out} // "$jd/$job->{name}.goo";
    my $st = STLSlicer::_slice_parts($out, $p, [map { { stl => $_->{stl}, ($_->{cuts} && @{ $_->{cuts} } ? (cuts => $_->{cuts}) : ()),
        ($p->{adaptive_lift} ? (loads => cup_loads($_)) : ()), place => {
        at_x => $_->{at}[0], at_y => $_->{at}[1], z_mm => $_->{z_mm},
        (grep({ $_ != 0 } @{ $_->{rotate} }) ? (rotation => STLSlicer::Plate::rotation_matrix($_->{rotate})) : ()) } } } @{ $plan->{placed} }]);
    my $sha = _sha256_file($out);
    my $ml = $st->{volume_mm3} / 1000;
    my $res = { job => $job->{name}, plan_hash => $plan->{plan_hash}, goo => $out, sha256 => $sha, layers => $st->{layers},
                print_time_s => int($st->{print_time_s} + 0.5),
                print_time => sprintf('%dh%02dm', int($st->{print_time_s} / 3600), int($st->{print_time_s} % 3600 / 60)),
                resin_ml => 0 + sprintf('%.2f', $ml), resin_g => 0 + sprintf('%.1f', $ml * $p->{density_g_ml}),
                cost => 0 + sprintf('%.2f', $ml / 1000 * $p->{price_per_l}), currency => $p->{currency},
                file_bytes => int($st->{file_bytes}), slice_seconds => 0 + sprintf('%.2f', $st->{seconds}) };
    _write_json("$jd/export.json", $res) unless $o{out};
    return $res;
}

# the suction cups of a placed part as extra peel loads [z0, z1, mm2] in plate z, for adaptive lift: the
# part's largest cup over the layers that have one (metrics count z from the part's bottom, at z_mm)
sub cup_loads ($v) {
    my $m = $v->{prepared} ? $v->{prepared}{check}{metrics} : $v->{metrics};
    return [] unless $m && ($m->{max_cup_mm2} // 0) > 0 && $m->{cup_z_mm};
    my ($z0, $z1) = @{ $m->{cup_z_mm} };
    return [[$v->{z_mm} + $z0, $v->{z_mm} + $z1, 0 + $m->{max_cup_mm2}]];
}

# rebuild the .goo from plan.json into a temp file and compare with the export
sub replay (%o) {
    my $jd = $o{job} or _refuse("job is required");
    my $ex = _read_json("$jd/export.json");
    my $plan = _read_json("$jd/plan.json");
    my $tmp = "$jd/.replay.goo";
    my $r = export(%o, plan_hash => $plan->{plan_hash}, out => $tmp);
    unlink $tmp;
    return { job => $jd, identical => $r->{sha256} eq $ex->{sha256} ? JSON::PP::true : JSON::PP::false,
             sha256 => $r->{sha256}, exported_sha256 => $ex->{sha256} };
}

1;
