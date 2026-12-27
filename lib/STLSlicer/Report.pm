package STLSlicer::Report;
# report.html for a plan (PLAN.md §5.8): one self-contained page (renders
# inlined) with the single human check first: what will happen and why, in
# plain words, built only from engine numbers. The model's notes are shown as
# its rationale, HTML-escaped. Deterministic: the same plan gives the same page.
use v5.36;
use MIME::Base64 qw(encode_base64);
use STLSlicer::Text ();

sub esc ($s) { my $t = "$s"; $t =~ s/&/&amp;/g; $t =~ s/</&lt;/g; $t =~ s/>/&gt;/g; $t =~ s/"/&quot;/g; $t =~ s/'/&#39;/g; $t }

my %SIDE = ('1,0,0' => '+x', '-1,0,0' => '-x', '0,1,0' => '+y', '0,-1,0' => '-y', '0,0,1' => '+z', '0,0,-1' => '-z');
# which part of the model a direction points at, in words: "+z side", "edge between its -z and -y sides",
# "-z side, tipped 30 deg toward -y", "corner between its ... sides"
sub side_name ($d) {
    my $len = sqrt($d->[0] ** 2 + $d->[1] ** 2 + $d->[2] ** 2) || 1;
    my @u = map { $_ / $len } @$d;
    my @ord = sort { abs($u[$b]) <=> abs($u[$a]) || $a <=> $b } 0 .. 2;
    my $nm = sub ($i) { ($u[$i] > 0 ? '+' : '-') . (qw(x y z))[$i] };
    return $nm->($ord[0]) . ' side' if abs($u[$ord[0]]) > 0.9998;
    my @ax = grep { abs($u[$_]) > 0.05 } @ord;
    if (@ax == 3 && abs($u[$ord[2]]) > 0.5) {                     # within about 10 deg of the corner
        return sprintf('corner between its %s, %s and %s sides', map { $nm->($_) } @ax);
    }
    if (@ax >= 2 && abs(abs($u[$ord[0]]) - abs($u[$ord[1]])) < 0.03 && abs($u[$ord[2]]) <= 0.05) {   # half way between two
        return sprintf('edge between its %s and %s sides', map { $nm->($_) } @ax[0, 1]);
    }
    my $deg = atan2(sqrt(1 - $u[$ord[0]] ** 2), abs($u[$ord[0]])) * 45 / atan2(1, 1);
    my @to = @ax > 1 ? @ax[1 .. $#ax] : ($ord[1]);                # a slight tip: toward the larger of the others
    return sprintf('%s side, tipped %.0f&deg; toward %s', $nm->($ord[0]), $deg, join(' and ', map { $nm->($_) } @to));
}

# a file as a data: URI (self-contained pages), '' when it cannot be read
sub data_uri ($path, $type = 'image/png') {
    open my $fh, '<:raw', $path or return '';
    local $/; my $b = <$fh>;
    return "data:$type;base64," . encode_base64($b, '');
}

sub img ($path) {
    my $u = data_uri($path);
    return $u eq '' ? '' : '<img alt="render" width="240" height="240" src="' . $u . '">';
}

sub expect_items ($v, $plan) {
    my ($m, $f) = ($v->{metrics}, $v->{flags});
    my @e;
    my $rot = $v->{rotate_source} // $v->{rotate};          # a supported part is sliced from its turned copy
    my $down = STLSlicer::Orient::down_of(STLSlicer::Plate::rotation_matrix($rot));
    my $sp = ($v->{prepared} && $v->{supports}) ? $v->{supports} : undef;
    $m = $v->{prepared}{check}{metrics} if $v->{prepared};    # the numbers of what is printed
    $f = $v->{prepared}{check}{flags} if $v->{prepared};
    if ($sp && $sp->{lift_mm} > 0) {
        push @e, sprintf("%s the model's <b>%s</b> faces down, toward the raft.", (grep({ $_ != 0 } @$rot) ? "It is turned from the file's orientation:" : "It prints as it stands in the file:"), side_name($down));
    } elsif (grep { $_ != 0 } @$rot) {
        push @e, sprintf("It is turned from the file's orientation: the model's <b>%s</b> faces the plate. That face comes out flat and slightly enlarged by the first layers, and it holds hard to the plate.", side_name($down));
    } else {
        push @e, "It prints as it stands in the file: the model's <b>-z</b> side faces the plate. That face comes out flat and slightly enlarged by the first layers, and it holds hard to the plate.";
    }
    push @e, sprintf("It stands directly on the plate on %.0f mm&sup2;. No supports are added, so nothing has to be cut off, but loosen it with a scraper held flat.", $m->{base_area_mm2})
        if $plan->{supports} ne 'presupported' && !$f->{needs_supports} && !$sp;
    if ($sp) {
        my $r = $sp->{by_reason};
        my @why = grep { defined } (
            $r->{island}     ? "$r->{island} under parts that would start in mid-air" : undef,
            $r->{cantilever} ? "$r->{cantilever} under overhangs that reach more than 3 mm past the layer below" : undef,
            $r->{shallow}    ? "$r->{shallow} under long shallow overhangs" : undef,
            $r->{base}       ? "$r->{base} under its lowest points" : undef,
            $r->{peel}       ? "$r->{peel} more spread under it to carry the peel load" : undef);
        my $outside = $sp->{points} - ($sp->{internal} // 0);
        push @e, sprintf("It gets <b>%d supports</b>: %s. Nothing else is supported; every other overhang holds itself.", $sp->{points}, join('; ', @why))
            if $outside > 0;
        push @e, sprintf("%d of them stand inside the hollow and hold up its inner roof; they stay inside and cannot be seen.", $sp->{internal})
            if $sp->{internal} && $outside > 0;
        push @e, sprintf("<b>%d supports inside the hollow</b> hold up its inner roof; they stay inside and cannot be seen. Nothing outside is supported.", $sp->{internal})
            if $sp->{internal} && $outside == 0;
        push @e, $sp->{lift_mm} > 0
            ? sprintf("It is lifted %.1f mm off the plate on a raft of %.0f mm&sup2;, so the raft holds the plate, not the part. %sTake the raft off the plate, then snap or clip the supports off the part; the tips are %.1f mm and leave small dots on the side that faces down.", $sp->{lift_mm}, $sp->{raft_mm2},
                ($sp->{raft_chamfer_mm} ? sprintf("Its edge slopes in %.1f mm at 45&deg;, so a scraper gets under it. ", $sp->{raft_chamfer_mm}) : ''), $sp->{tip_d_mm} // 0.4)
            : $outside > 0 ? sprintf("It still stands on the plate on its own base (%.0f mm&sup2;); the supports stand on the plate next to it. Clip them off after washing; the tips leave small dots.", $m->{base_area_mm2})
            : sprintf("It stands directly on the plate on %.0f mm&sup2;; loosen it with a scraper held flat.", $m->{base_area_mm2});
        push @e, sprintf("The tips are %.2f mm instead of %.2f mm: the part hangs on them while it peels off the film, and wider tips carry that with fewer supports.", $sp->{tip_d_mm}, $sp->{tip_d_from_mm})
            if $sp->{tip_d_from_mm};
        push @e, sprintf("%d supports share %s: each goes in at 45&deg; below its tip, so fewer columns stand on the %s.", $sp->{merged},
                         $sp->{trunks} == 1 ? 'one trunk' : "$sp->{trunks} trunks", $sp->{lift_mm} > 0 ? 'raft' : 'plate')
            if $sp->{trunks};
        push @e, sprintf("%s join again below their knees, each pair on one thicker column (%d columns where there were %d).",
                         $sp->{trunks2} == 1 ? 'Two of the trunks' : sprintf('%d pairs of trunks', $sp->{trunks2}),
                         $sp->{trunks} - $sp->{trunks2}, $sp->{trunks})
            if $sp->{trunks2};
        push @e, sprintf("%d support(s) have no straight way down past the part, so they go aside at 45&deg; below the tip and then down, instead of standing on it.", $sp->{routed}) if $sp->{routed};
        push @e, sprintf("<b>%d support(s) stand on the part itself</b> (no way down to the plate, straight or at 45&deg;); they leave marks on the surface below them too.", $sp->{on_part}) if $sp->{on_part};
        if (my $ct = $sp->{contacts}) {
            push @e, sprintf("Every tip was checked on the exact surface (moved at most %.2f mm from the planning grid).", $ct->{max_snap_mm})
                unless $ct->{no_contact} || $ct->{through_part} || $ct->{touch_part};
            push @e, sprintf("<b>%d tip(s) found no surface</b> right above them on the exact mesh and may end in air: look at the supports in the preview.", $ct->{no_contact}) if $ct->{no_contact};
            push @e, sprintf("<b>%d support(s) pass through the part</b> on the way down and fuse into it there.", $ct->{through_part}) if $ct->{through_part};
            push @e, sprintf("<b>%d support(s) touch the part with their base or shaft</b>, away from the tip; they fuse to it there and leave a scar to cut off.", $ct->{touch_part}) if $ct->{touch_part};
        }
        if (my $cs = $sp->{cosmetic_tips}) {
            push @e, sprintf("<b>%d tip(s) touch the cosmetic side %s</b>; each leaves a small dot there to sand.", $cs->{$_}, esc($_)) for sort keys %$cs;
        }
        push @e, sprintf("The supports%s use about %.1f ml of resin.", ($sp->{lift_mm} > 0 ? ' and raft' : ''), $sp->{support_ml}) if $outside > 0;
    }
    if (my $h = $v->{prepared} && $v->{hollow}) {
        push @e, sprintf("It is <b>hollow</b>, with %.1f mm walls: about %.1f ml of resin as printed%s, instead of %.1f ml solid.", $h->{wall_mm}, $v->{prepared}{resin_ml},
            ($sp ? ' (supports included)' : ''), $h->{solid_ml});
    }
    if ($v->{prepared} && $v->{hollow} && $v->{hollow}{lattice_mm}) {
        my $h = $v->{hollow};
        push @e, sprintf("Inside, a <b>lattice</b> of %.1f mm struts on a %.0f mm grid (%.1f ml) holds the inner roof; its struts lean 55&deg; from level, so they need no supports of their own.",
                         $h->{lattice_d_mm}, $h->{lattice_mm}, $h->{lattice_ml});
        push @e, sprintf("Only the struts that reach the roof are kept (%d of %d); the ones that would end on a wall hold nothing and are left out.",
                         $h->{lattice_struts}, $h->{lattice_struts_of}) if $h->{lattice_struts_of};
        if ($h->{lattice_from_mm}) {
            my ($t0) = grep { $_->{lattice_mm} == $h->{lattice_from_mm} } @{ $h->{lattice_tried} // [] };
            push @e, sprintf("The grid is %.0f mm instead of %.0f mm: on the wider grid the roof between struts still needed %d internal supports%s.",
                             $h->{lattice_mm}, $h->{lattice_from_mm}, ($t0 ? $t0->{internal} : 0),
                             ($v->{supports} && $v->{supports}{internal} ? sprintf(', now %d', $v->{supports}{internal}) : ', now none'));
        }
    }
    if (my $lo = $v->{prepared} && $v->{lattice_offer}) {
        push @e, $lo->{chosen}
            ? sprintf("Without the lattice the inner roof needed %d supports inside (%.1f ml of resin in all); with it %d (%.1f ml).", $lo->{internal_without}, $lo->{resin_ml_without}, $lo->{internal_with}, $lo->{resin_ml_with})
            : sprintf("A lattice was tried (%d supports inside without it) but its plan was not clean, so the inner roof stands on supports.", $lo->{internal_without});
    }
    if (my $d = $v->{prepared} && $v->{drains}) {
        my @h = @{ $d->{holes} };
        my %dir = ('+x' => 'the +x side', '-x' => 'the -x side', '+y' => 'the +y side', '-y' => 'the -y side', '+z' => 'the top', '-z' => 'the bottom');
        push @e, sprintf("<b>%d drain hole%s</b> of %.1f mm (%s) let the resin inside run out and air in; the lower one drains, the upper one vents. Rinse the inside through them and cure it with them open; plug them afterwards if you like.",
            scalar @h, (@h == 1 ? '' : 's'), $h[0]{d_mm}, join(', ', map { sprintf('in %s at z %.1f mm of the part as printed', $dir{ $_->{dir} } // $_->{dir}, $_->{at}[2]) } @h)) if @h;
        push @e, sprintf("%d of them drain%s a pocket that would keep resin while the part hangs from the plate after printing (it hangs top down, so resin runs toward the last layers).",
            $d->{pockets}, ($d->{pockets} == 1 ? 's' : '')) if $d->{pockets};
        push @e, sprintf("<b>%.2f ml of resin stays in pockets</b> while it hangs from the plate (no hole found for them): turn the part to empty them while rinsing.", $d->{hang_ml})
            if ($d->{hang_ml} // 0) >= 0.05;
        my @c = grep { defined $_->{cosmetic} } @h;
        push @e, sprintf("<b>%d drain hole%s go%s through the cosmetic side %s</b>: the cavity has no other way out in this orientation.",
            scalar @c, (@c == 1 ? '' : 's'), (@c == 1 ? 'es' : ''), esc(join(', ', do { my %u; grep { !$u{$_}++ } map { $_->{cosmetic} } @c }))) if @c;
    }
    push @e, "The model carries its own supports (presupported); they are sliced as they are." if $plan->{supports} eq 'presupported';
    push @e, sprintf("Its inside is open toward the vat (a suction cup of up to %.0f mm&sup2; between z %.1f and %.1f mm). Each peel pulls on it, which is why it sticks harder than its contact area suggests. Expect resin in the cavity when it comes up: let it drain, or tilt the plate, before taking it off.",
        $m->{max_cup_mm2}, @{ $m->{cup_z_mm} }) if $f->{suction};
    push @e, sprintf("A shallow pocket under it (%.0f mm&sup2;) is closed off by the plate and holds liquid resin, which runs out when the part comes off.", $m->{base_pocket_mm2})
        if $m->{base_pocket_mm2} >= 10;
    push @e, sprintf("%.0f mm&sup2; of near-flat ceilings print over open space; those undersides may come out rough or sag a little.", $m->{ceiling_mm2}) if $f->{large_ceiling};
    push @e, sprintf("%.2f ml of resin stays trapped inside (below the 1 ml limit for drain holes).", $m->{trapped_ml}) if $m->{trapped_ml} >= 0.05 && !$f->{needs_drains};
    push @e, sprintf("Overhangs reach at most %.1f mm past the layer below (the limit is 3 mm).", $m->{max_cantilever_mm}) if $m->{max_cantilever_mm} > 1.5 && !$f->{needs_supports} && !$sp;
    push @e, sprintf("Orientation %s was tried first but %s (%s); this is the next one that keeps the cosmetic sides up.", esc($_->{orient}),
                     $_->{clean} ? 'its supports touch a cosmetic side' : 'supports did not fix it', esc(join(', ', @{ $_->{left} })))
        for @{ $v->{orient_skipped} // [] };
    if (($v->{design} // '') eq 'own') {
        my %acc = map { ($_ => 1) } @{ $v->{accepted} // [] };
        push @e, 'Your own design: no changes are proposed for this orientation.' unless @{ $v->{proposals} // [] };
        for my $pr (@{ $v->{proposals} // [] }) {
            push @e, sprintf('Proposed change <b>%s</b> (your own design): %s. %s', esc($pr->{id}), esc($pr->{why}),
                $acc{ $pr->{id} } ? '<b>Accepted: it is in this plan.</b>'
                                  : sprintf('Not applied; to apply it, plan again with <code>"accept": ["%s"]</code> for this part%s.', esc($pr->{id}),
                                            defined $pr->{orient} && $pr->{orient} ne $v->{orient} ? sprintf(' (with <code>"orient"</code> auto or %s)', esc($pr->{orient})) : ''));
        }
    }
    if ($v->{mesh_repaired} && @{ $v->{mesh_repaired} }) {
        push @e, 'The file was repaired before slicing: ' . esc(join('; ', @{ $v->{mesh_repaired} })) . '. Nothing else of the shape was changed.';
    }
    if (my $t = $v->{cosmetic_tilt}) {
        my @s = map { my $a = $t->{$_}; sprintf('%s %s', esc($_), $a <= 10 ? 'faces up (no layer steps)' : abs($a - 90) <= 10 ? 'is a vertical wall (fine layer lines, no steps)'
                                                       : $a < 90 ? "leans $a&deg; from up (fine layer steps show)" : sprintf('faces %d&deg; below level (rougher steps)', $a - 90)) } sort keys %$t;
        push @e, 'Cosmetic sides: ' . join('; ', @s) . '.' if @s;
    }
    if (my $o = $v->{hollow_offer}) {
        push @e, $o->{chosen}
            ? sprintf("Hollowing was chosen because %s.", esc($o->{why}))
            : $o->{cavity_ml} > 0
              ? sprintf("Hollowing was offered: with %.1f mm walls it would use %.1f ml instead of %.1f ml, and need drain holes. Not chosen: %s. Say so to hollow it anyway.", $o->{wall_mm}, $o->{hollow_ml}, $o->{solid_ml}, esc($o->{why}))
              : sprintf("Hollowing was offered, but the part is too thin for %.1f mm walls; it prints solid (%.1f ml).", $o->{wall_mm}, $o->{solid_ml});
    }
    return @e;
}

sub plate_svg ($plan, $job) {
    my ($PX, $PY) = (218.88, 122.88);
    my $s = 2.4;
    my $out = sprintf('<svg xmlns="http://www.w3.org/2000/svg" width="%d" height="%d" viewBox="0 0 %.2f %.2f" role="img" aria-label="plate layout">',
        $PX * $s, $PY * $s, $PX, $PY);
    $out .= sprintf('<rect x="0" y="0" width="%.2f" height="%.2f" fill="#eef1f4" stroke="#8a96a3" stroke-width="0.6"/>', $PX, $PY);
    for my $v (@{ $plan->{placed} }) {
        my ($w, $d) = @{ $v->{size_mm} }[0, 1];
        my $x = $v->{at}[0] - $w / 2, my $y = $PY - ($v->{at}[1] + $d / 2);   # plate y up
        $out .= sprintf('<rect x="%.2f" y="%.2f" width="%.2f" height="%.2f" fill="#c9d7e6" stroke="#3a5a80" stroke-width="0.5"/>', $x, $y, $w, $d);
        $out .= sprintf('<text x="%.2f" y="%.2f" font-size="5" text-anchor="middle" fill="#1d2b3a">%s</text>', $v->{at}[0], $PY - $v->{at}[1] + 1.8,
            esc("part $v->{part}" . ($v->{copy} > 1 ? ".$v->{copy}" : '')));
    }
    return $out . '</svg>';
}

# the page head and the style sheet, shared with the strength report (STLSlicer::StrengthReport)
sub page_head ($title) {
    my $h = "<!DOCTYPE html>\n<html lang=\"en\"><head><meta charset=\"utf-8\"><title>" . esc($title) . "</title>\n";
    $h .= <<'CSS';
<meta name="viewport" content="width=device-width, initial-scale=1">
<style>
body{font:15px/1.45 system-ui,sans-serif;max-width:980px;margin:24px auto;padding:0 16px;color:#1d2b3a}
h1{font-size:22px;margin:0 0 4px} h2{font-size:18px;margin:28px 0 8px} h3{font-size:16px;margin:0 0 6px}
.meta{color:#5b6b7b} .check{border:2px solid #3a5a80;border-radius:8px;padding:12px 16px;background:#f6f9fc}
.bad{border-color:#b3261e;background:#fdf3f2} .part{display:flex;flex-wrap:wrap;gap:16px;margin:14px 0;align-items:flex-start}
.part img{border:1px solid #d5dbe1;border-radius:6px;background:#000;flex:none;max-width:100%;height:auto} .part>div{flex:1 1 300px;min-width:0}
ul{margin:6px 0;padding-left:20px} body *{overflow-wrap:break-word} svg{max-width:100%;height:auto} .wide{overflow-x:auto}
table{border-collapse:collapse;font-size:13px} td,th{border:1px solid #d5dbe1;padding:3px 8px;text-align:right}
th{background:#eef1f4} td:first-child,th:first-child{text-align:left} .notes{white-space:pre-wrap;background:#fffbe6;border:1px solid #e8dca0;padding:8px 12px;border-radius:6px}
code{background:#eef1f4;padding:0 4px;border-radius:3px} footer{margin-top:28px;color:#5b6b7b;font-size:12px}
</style></head><body>
CSS
    return $h;
}

sub write ($path, $job, $plan, $jd) {
    my $clean = $plan->{verify}{clean};
    my $h = page_head("Print plan: $job->{name}");
    $h .= '<h1>' . esc("Print plan: $job->{name}") . "</h1>\n";
    $h .= '<p class="meta">' . esc(sprintf('%s, resin %s, %.3f mm layers, about %.1f h.%s%s%s Plan %s.', $plan->{printer}, $plan->{resin}, $plan->{layer_mm}, $plan->{hours},
        ($plan->{bottom_xy_comp_mm} ? sprintf(' The bottom layers shrink by %.2f mm in x and y (elephant-foot compensation).', $plan->{bottom_xy_comp_mm}) : ''),
        ($plan->{hole_comp} ? sprintf(' Holes up to %g mm grow by %.2f mm in x and y in every layer (hole compensation: the resin closes them that much).', $plan->{hole_comp}{max_d_mm}, $plan->{hole_comp}{mm}) : ''),
        ($plan->{adaptive_lift} ? sprintf(' Adaptive lift: layers up to %.0f mm2 (cured area plus suction cups) lift up to %.1fx faster (never past the second stage\'s speed), layers from %.0f mm2 %.1fx slower and %.1f mm higher%s; the time above is without it, the .goo has the time as printed.',
            @{ $plan->{adaptive_lift} }{qw(small_mm2 fast large_mm2)}, 1 / $plan->{adaptive_lift}{slow}, $plan->{adaptive_lift}{extra_mm},
            $plan->{adaptive_lift}{jump_mm2} ? sprintf(', and so does a layer more than %.0f mm2 larger than the one below', $plan->{adaptive_lift}{jump_mm2}) : '') : ''), $plan->{plan_hash})) . "</p>\n";
    $h .= '<p class="meta">' . esc('Layer lines: ' . $plan->{layer_advice}{why} . '.') . "</p>\n" if $plan->{layer_advice};

    $h .= '<div class="check' . ($clean ? '' : ' bad') . '"><h2 style="margin-top:0">' . ($clean ? 'One check before printing' : 'Not ready to print') . "</h2>\n";
    if ($clean) {
        my $any_sup = grep { $_->{prepared} && $_->{supports} && $_->{supports}{points} > ($_->{supports}{internal} // 0) } @{ $plan->{placed} };
        $h .= "<p>Look at how each part will stand on the plate. <b>Approve if no show face (a face that must look good) is on the plate"
            . ($any_sup ? " or under the supports" : '') . ".</b> If one is, say which side, and the plan is made again with that side kept up.</p>\n";
    } else {
        $h .= "<p>The plan did not verify, so it cannot be exported:</p><ul>" . join('', map { '<li>' . esc($_) . '</li>' } @{ $plan->{verify}{problems} }) . "</ul>\n";
    }
    my %seen;
    for my $v (@{ $plan->{placed} }) {
        next if $seen{ $v->{part} }++;
        my $copies = grep { $_->{part} == $v->{part} } @{ $plan->{placed} };
        $h .= '<div class="part">' . img("$jd/renders/plan_part$v->{part}.png") . '<div><h3>'
            . esc(sprintf('Part %d%s%s: %s', $v->{part}, (defined $v->{name} ? " ($v->{name})" : ''), ($copies > 1 ? " x$copies" : ''), $v->{label})) . "</h3>\n<ul>"
            . join('', map { "<li>$_</li>" } expect_items($v, $plan)) . "</ul>"
            . (@{ $v->{cosmetic} } ? '<p>Kept off the plate as show faces: ' . esc(join(', ', map { ref $_ ? "[@$_]" : $_ } @{ $v->{cosmetic} })) . '.</p>' : '')
            . "</div></div>\n";
    }
    $h .= "</div>\n";

    if (length $plan->{notes}) {
        $h .= "<h2>Why (the assistant's notes)</h2>\n<div class=\"notes\">" . esc($plan->{notes}) . "</div>\n";
    }
    $h .= "<h2>Plate</h2>\n" . plate_svg($plan, $job) . "\n";
    if (@{ $plan->{verify}{risks} }) {
        $h .= "<h2>Risks the engine found</h2>\n<ul>" . join('', map { '<li>' . esc($_) . '</li>' } @{ $plan->{verify}{risks} }) . "</ul>\n";
    }
    $h .= "<h2>Numbers</h2>\n<div class=\"wide\"><table><tr><th>part</th><th>orientation</th><th>score</th><th>height mm</th><th>base mm&sup2;</th><th>peak peel mm&sup2;</th><th>cup mm&sup2;</th><th>overhang reach mm</th><th>trapped ml</th><th>supports</th><th>lift mm</th><th>hollow</th><th>holes</th><th>resin ml</th><th>at (x, y) mm</th></tr>\n";
    for my $v (@{ $plan->{placed} }) {
        my $m = $v->{metrics};
        $h .= '<tr>' . join('', map { '<td>' . esc($_) . '</td>' }
            ("$v->{part}" . ($v->{copy} > 1 ? ".$v->{copy}" : ''), "$v->{orient} [" . join(', ', @{ $v->{rotate_source} // $v->{rotate} }) . "]", $v->{score},
             $m->{height_mm}, $m->{base_area_mm2}, $m->{peak_load_mm2}, $m->{max_cup_mm2}, $m->{max_cantilever_mm}, $m->{trapped_ml},
             ($v->{prepared} && $v->{supports} ? ($v->{supports}{points}, $v->{supports}{lift_mm}) : (0, 0)),
             ($v->{prepared} && $v->{hollow} ? "$v->{hollow}{wall_mm} mm walls" : 'solid'),
             ($v->{prepared} && $v->{drains} ? scalar @{ $v->{drains}{holes} } : 0),
             ($v->{prepared} ? $v->{prepared}{resin_ml} : $v->{hollow_offer} ? $v->{hollow_offer}{solid_ml} : ''),
             sprintf('%.1f, %.1f', @{ $v->{at} }))) . "</tr>\n";
    }
    $h .= "</table></div>\n";
    $h .= '<footer>' . esc("stl2goo $plan->{engine}. Every number on this page comes from the engine; only the notes are the assistant's words. Supports: $plan->{supports}; hollowing: $plan->{hollow}. Export needs plan_hash $plan->{plan_hash}.") . "</footer>\n</body></html>\n";
    open my $fh, '>:raw:utf8', "$path.tmp" or die "cannot write $path: $!\n";
    print $fh STLSlicer::Text::chars($h); close $fh or die "cannot write $path: $!\n";
    rename "$path.tmp", $path or die "cannot rename $path: $!\n";
}

1;
