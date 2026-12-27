# stl-strength report (PLAN M12): the verdict sentences, escaping, the limits always visible, no scripts
# or external requests, name rules, the refusal on a foreign folder, overwrite of its own, the same
# bytes twice, the files list (report first, the same form as stl2goo's), too-long notes refused.
use v5.36;
use strict;
use warnings;
use Test::More;
use File::Path ();
use File::Temp ();
use FindBin ();
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/../blib/arch";
use lib "$FindBin::Bin/lib";
use TestSTL qw(box_tris write_stl run_bin);
use STLSlicer::StrengthReport ();

chdir "$FindBin::Bin/.." or die "cannot chdir to the repository";
my $tmp = File::Temp::tempdir(CLEANUP => 1);
my $bin = 'bin/stl-strength';
my $beam = "$tmp/beam.stl";
write_stl($beam, box_tris(0, 0, 0, 60, 14, 14));
my @base = ('--stl', $beam, '--fix', '-x', '--load', '+x=0,0,-1', '--cell', '2', '--no-compare', '--elongation-pct', '5');
sub slurp ($f) { open my $h, '<:raw', $f or die "$f: $!"; local $/; my $b = <$h>; close $h; $b }

# 1. the three verdict sentences (the function the report uses)
{
    my ($cl1, $s1) = STLSlicer::StrengthReport::verdict({ ok => 1, governing => 8.12, wanted => 2.5 });
    is($s1, 'Holds: safety factor 8.12, wanted 2.5.', 'verdict true: "Holds: safety factor X, wanted Y."');
    is($cl1, 'check', '... the good look');
    my ($cl2, $s2) = STLSlicer::StrengthReport::verdict({ ok => 0, governing => 0.8, wanted => 2.5, note => 'x' });
    is($s2, 'Does not hold: safety factor 0.8, wanted 2.5.', 'verdict false: "Does not hold: safety factor X, wanted Y."');
    is($cl2, 'bad', '... the bad look');
    my ($cl3, $s3) = STLSlicer::StrengthReport::verdict({ ok => undef, governing => undef, wanted => 2.5,
        note => 'no tensile strength given (--strength-mpa or the resin datasheet tensile_mpa): no safety factor' });
    like($s3, qr/\ACannot tell: no tensile strength given/, 'verdict null: "Cannot tell: " and the note');
    is($cl3, 'unknown', '... a neutral look, never the good one');
    ok(!grep({ /\bsafe\b/i } $s1, $s2, $s3), 'the word "safe" is never used');
}

# 2. a named run with a note and a file name that hold markup
my $evil = "$tmp/<script>x.stl";
write_stl($evil, box_tris(0, 0, 0, 60, 14, 14));
my $dirA = "$tmp/a";
mkdir $dirA;
my $note = 'hook <script>alert(1)</script> & "2 kg" bag';
my ($c, $j) = run_bin($bin, '--stl', $evil, '--fix', '-x', '--load', '+x=0,0,-1', '--cell', '2', '--no-compare',
                      '--strength-mpa', '50', '--elongation-pct', '5', '--notes', $note, '--dir', $dirA, '--name', 'shelf');
is($c, 0, 'named run: ok') or diag explain $j;
my $folder = "$dirA/shelf";
my $html = slurp("$folder/report.html");
ok($html !~ /<script/i, 'report: no <script (the notes and the file name are escaped)');
like($html, qr/&lt;script&gt;alert\(1\)/, 'report: the note is escaped and shown');
like($html, qr/&lt;script&gt;x\.stl/, 'report: the file name is escaped in the footer');
like($html, qr/Holds: safety factor/, 'report: the verdict sentence');
like($html, qr/the assistant's reading/, 'report: the notes are headed as the assistant\'s reading');
ok($html !~ /https?:\/\/|<script|\burl\(/i, 'report: no http(s) address, no script, no url()');
ok(index($html, 'name="viewport"') > 0, 'report: a viewport line for phones');
my $limits = () = $html =~ /<li>(?:linear and static only|about \+-30|datasheet values|small holes)/g;
is($limits, 4, 'report: all four limits are in the page, not collapsed');
like($html, qr/<h2>Limits<\/h2>/, 'report: the limits heading');
is_deeply([map { m{([^/]+)\z} ? $1 : $_ } @{ $j->{files} }], ['report.html', 'strength.json', 'setup.png', 'stress.png', 'section.png'],
          'files: the report first, then strength.json and the pictures');
is(scalar(grep { m{\A\Q$folder\E/} } @{ $j->{files} }), 5, 'files: the same form as stl2goo (the folder as given, then the name)');
ok(!(grep { !-f $_ } @{ $j->{files} }), 'files: every listed file exists');
like($j->{next} // '', qr/report\.html/, 'next: says to show the report');
is($j->{inputs}{notes}, $note, 'inputs: the notes are kept as given');
is_deeply($j->{inputs}{fix}, ['-x'], 'inputs: the fixes');

# 3. a run that cannot tell (no strength) and one that does not hold
{
    my $d = "$tmp/b";
    mkdir $d;
    my ($c2, $j2) = run_bin($bin, @base, '--dir', $d, '--name', 'nostrength');
    is($c2, 0, 'no strength: ok') or diag explain $j2;
    like(slurp("$d/nostrength/report.html"), qr/Cannot tell: no tensile strength given/, 'no strength: "Cannot tell", with the reason');
    my ($c3) = run_bin($bin, @base, '--strength-mpa', '0.001', '--dir', $d, '--name', 'weak');
    is($c3, 0, 'weak: ok');
    like(slurp("$d/weak/report.html"), qr/Does not hold: safety factor/, 'a factor under the wanted: "Does not hold"');
}

# 4. name rules, a foreign folder, overwrite of its own, the same bytes twice, too-long notes
{
    my ($c1, $j1) = run_bin($bin, @base, '--dir', $dirA, '--name', '../evil');
    is($c1, 2, 'a name with a path is refused');
    ok(scalar @{ $j1->{error}{options} // [] }, '... with the options');
    my ($c2) = run_bin($bin, @base, '--dir', $dirA, '--name', 'bad name');
    is($c2, 2, 'a name with a space is refused');
    my $foreign = "$tmp/c/other";
    File::Path::make_path($foreign);
    open my $fh, '>', "$foreign/job.json" or die; print $fh "{}"; close $fh;
    my ($c3, $j3) = run_bin($bin, @base, '--dir', "$tmp/c", '--name', 'other');
    is($c3, 2, 'a folder with other content (no strength.json) is refused');
    like($j3->{error}{reason} // '', qr/not a stl-strength folder/, '... and the reason says so');
    my ($c4) = run_bin($bin, @base, '--strength-mpa', '50', '--dir', $dirA, '--name', 'shelf');
    is($c4, 0, 'a folder made by stl-strength is overwritten');
    my $dirB = "$tmp/d";
    mkdir $dirB;
    my ($c5) = run_bin($bin, @base, '--strength-mpa', '50', '--dir', $dirB, '--name', 'shelf');
    is($c5, 0, 'the same input in a second folder');
    is(slurp("$dirB/shelf/report.html"), slurp("$dirA/shelf/report.html"), 'the same input gives the same report bytes (folder paths are not in it)');
    my ($c7, $j7) = run_bin($bin, @base, '--notes', ('x' x 2001), '--dir', $dirB, '--name', 'long');
    is($c7, 2, 'notes over 2000 characters are refused');
    like($j7->{error}{reason} // '', qr/at most 2000 characters/, '... with the cap');
    my ($c8) = run_bin($bin, @base, '--notes', 'x', '--name', 'no-dir');
    is($c8, 2, '--name without --dir is refused');
}


# 2. the headline: the factor after the cell-size check; 3 significant digits that never flip the verdict
{
    my @warn;
    local $SIG{__WARN__} = sub { push @warn, @_ };
    my (undef, $h1) = STLSlicer::StrengthReport::verdict({ ok => 1, governing => 8.1234567, checked => 5.16, wanted => 2.5 });
    is($h1, 'Holds: safety factor 5.16 after the cell-size check (8.12 before), wanted 2.5.', 'headline after the cell-size check');
    my (undef, $h2) = STLSlicer::StrengthReport::verdict({ ok => 0, governing => 2.4996, wanted => 2.5 });
    is($h2, 'Does not hold: safety factor 2.4996, wanted 2.5.', 'rounding keeps 2.4996 from reading as 2.5');
    my (undef, $h3) = STLSlicer::StrengthReport::verdict({ ok => 1, governing => 2.5004, wanted => 2.5 });
    is($h3, 'Holds: safety factor 2.5, wanted 2.5.', '2.5004 reads as 2.5, which holds');
    my ($c4, $h4) = STLSlicer::StrengthReport::verdict({ ok => undef, governing => undef, wanted => 2.5, note => 'no tensile strength given' });
    is($c4, 'unknown', 'no factor: cannot tell');
    like($h4, qr/\ACannot tell: no tensile strength given/, '... with the note');
    is(scalar @warn, 0, 'no warnings from a missing factor');
}

# 3. UTF-8 in --notes and in a file name: written once (report.html, strength.json, stdout); bad UTF-8 refused
my $dirU = "$tmp/utf";
{
    mkdir $dirU;
    my $notes = "crochet \xc3\xa9, 2 \xc2\xb5m \xc2\xb1";       # the bytes argv carries
    my $stlU = "$tmp/b\xc3\xa9.stl";
    write_stl($stlU, box_tris(0, 0, 0, 60, 14, 14));
    my @args = ('--stl', $stlU, '--fix', '-x', '--load', '+x=0,0,-1', '--cell', '2', '--no-compare', '--elongation-pct', '5', '--strength-mpa', '50');
    my ($c, $j) = run_bin($bin, @args, '--notes', $notes, '--dir', $dirU, '--name', 'utf');
    is($c, 0, 'UTF-8 notes and file name: the run succeeds') or diag explain $j;
    my $html = slurp("$dirU/utf/report.html");
    my $json = slurp("$dirU/utf/strength.json");
    my $want = "crochet \xc3\xa9, 2 \xc2\xb5m \xc2\xb1";
    is(scalar(() = $html =~ /\Q$want\E/g), 1, 'report.html: the notes once, as UTF-8');
    ok(index($html, "Part file b\xc3\xa9.stl") >= 0, 'report.html: the file name once, as UTF-8');
    ok(index($html, "\xc3\x83") < 0 && index($json, "\xc3\x83") < 0, 'no double encoding (C3 83) in report.html or strength.json');
    ok(index($json, $want) >= 0, 'strength.json: the notes as UTF-8');
    is($j->{inputs}{notes}, "crochet \x{e9}, 2 \x{b5}m \x{b1}", 'stdout JSON: the notes as text');
    like($j->{stl}, qr/b\x{e9}\.stl\z/, 'stdout JSON: the file name as text');
    ok($html !~ /Engine stl2goo/ && $html =~ /stl-strength \(printkit /, 'footer names stl-strength');
    ok($html =~ /<div class="check">/ && $html !~ /check check/, 'the verdict box has the class check, once');
    like($html, qr/relative residual.{0,120}?\d+, \d\.\de[-+]\d\d/s, 'the relative residual is printed with %.1e');
    ok(exists $j->{safety} && !defined $j->{safety}{checked}, 'safety.checked is null without a cell-size check');
    my ($c2, $j2) = run_bin($bin, @args, '--notes', "bad \xff", '--dir', $dirU, '--name', 'bad');
    is($c2, 2, 'invalid UTF-8 notes are refused');
    is($j2->{error}{reason} // '', '--notes is not valid UTF-8', '... with the reason');
    ok(!-e "$dirU/bad", '... and nothing is written');
}



# 4. the verdict box keeps its frame: class "check" when it holds, "check bad" and "check unknown" otherwise
{
    my $dirC = "$tmp/cls";
    mkdir $dirC;
    my ($c1) = run_bin($bin, @base, '--strength-mpa', '50', '--dir', $dirC, '--name', 'holds');
    is($c1, 0, 'holding case runs');
    like(slurp("$dirC/holds/report.html"), qr/<div class="check"><h2/, 'holding: class "check"');
    my ($c2) = run_bin($bin, @base, '--strength-mpa', '0.01', '--dir', $dirC, '--name', 'fails');
    is($c2, 0, 'failing case runs');
    like(slurp("$dirC/fails/report.html"), qr/<div class="check bad"><h2/, 'not holding: class "check bad"');
    my ($c3) = run_bin($bin, @base, '--dir', $dirC, '--name', 'unknown');
    is($c3, 0, 'no-strength case runs');
    like(slurp("$dirC/unknown/report.html"), qr/<div class="check unknown"><h2/, 'no strength: class "check unknown"');
}


done_testing;
