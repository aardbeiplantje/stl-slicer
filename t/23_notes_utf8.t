# stl2goo: UTF-8 in --notes and --choices is written once (report.html, plan.json, stdout); bad UTF-8 is refused
use v5.36;
use Test::More;
use lib 'blib/lib', 'blib/arch', 'lib', 't/lib';
use File::Path qw(make_path remove_tree);
use TestSTL qw(box_tris write_stl run_cli);

$ENV{STL2GOO_PROFILES} //= 'profiles';
$ENV{SOURCE_DATE_EPOCH} = 1766400000;
sub slurp ($f) { open my $h, '<:raw', $f or die "$f: $!"; local $/; my $b = <$h>; close $h; $b }

my $T = 't/tmp23'; remove_tree($T); make_path("$T/slices");
write_stl("$T/cup.stl", box_tris(0, 0, 0, 20, 20, 2), box_tris(0, 0, 0, 2, 20, 12), box_tris(18, 0, 0, 20, 20, 12),
    box_tris(0, 0, 0, 20, 2, 12), box_tris(0, 18, 0, 20, 20, 12));
my $J = "$T/slices/plate";
my ($rc, $j) = run_cli('inspect', '--stl', "$T/cup.stl", '--name', 'plate', '--dir', "$T/slices", '--top', '3');
is $rc, 0, 'inspect' or diag explain $j;

my $want = "crochet \xc3\xa9, 2 \xc2\xb5m \xc2\xb1";
($rc, $j) = run_cli('plan', '--job', $J, '--orient', 'auto', '--supports', 'none', '--notes', $want);
is $rc, 0, 'plan with UTF-8 notes' or diag explain $j;
my $html = slurp("$J/report.html");
is scalar(() = $html =~ /\Q$want\E/g), 1, 'report.html: the notes once, as UTF-8';
ok index($html, "\xc3\x83") < 0, 'report.html: no double encoding (C3 83)';
ok index(slurp("$J/plan.json"), $want) >= 0, 'plan.json: the notes as UTF-8';

($rc, $j) = run_cli('plan', '--job', $J, '--orient', 'auto', '--supports', 'none', '--choices', qq({"parts":[{"orient":"auto"}],"notes":"caf\\u00e9"}));
is $rc, 0, 'plan with a JSON escape in --choices' or diag explain $j;
ok index(slurp("$J/report.html"), "caf\xc3\xa9") >= 0, '--choices \\u00e9 is written as the UTF-8 letter, once';

($rc, $j) = run_cli('plan', '--job', $J, '--notes', "bad \xff");
is $rc, 2, 'invalid UTF-8 notes are refused';
is $j->{error}{reason}, '--notes is not valid UTF-8', '... with the reason';

# a non-ASCII name in a non-ASCII folder, through inspect, plan, export and replay; the text in job.json and stdout is right
my $dir = "$T/d\xc3\xa9";
make_path("$dir/slices");
my $stl = "$dir/b\xc3\xa9.stl";
write_stl($stl, box_tris(0, 0, 0, 20, 20, 2), box_tris(0, 0, 0, 2, 20, 12), box_tris(18, 0, 0, 20, 20, 12),
    box_tris(0, 0, 0, 20, 2, 12), box_tris(0, 18, 0, 20, 20, 12));
my $JU = "$dir/slices/plate";
($rc, $j) = run_cli('inspect', '--stl', $stl, '--name', 'plate', '--dir', "$dir/slices", '--top', '3');
is $rc, 0, 'inspect: a non-ASCII name in a non-ASCII folder' or diag explain $j;
like $j->{parts}[0]{stl}, qr/b\x{e9}\.stl\z/, 'inspect stdout: the name as text';
like $j->{parts}[0]{stl}, qr/d\x{e9}/, 'inspect stdout: the folder as text';
my $jobtxt = slurp("$JU/job.json");
ok index($jobtxt, "b\xc3\xa9.stl") >= 0, 'job.json: the name as UTF-8, the same bytes HEAD writes';
ok index($jobtxt, "\xc3\x83") < 0, 'job.json: no double encoding';
($rc, $j) = run_cli('plan', '--job', $JU, '--orient', 'auto', '--supports', 'none', '--notes', "cr\xc3\xa9");
is $rc, 0, 'plan from the job.json just written' or diag explain $j;
my $hash = $j->{plan_hash};
($rc, $j) = run_cli('export', '--job', $JU, '--plan-hash', $hash);
is $rc, 0, 'export with the non-ASCII job';
($rc, $j) = run_cli('replay', '--job', $JU);
is $rc, 0, 'replay with the non-ASCII job';

# the job.json of an earlier build (raw UTF-8 path, the same bytes) plans as before
{
    my $old = "$dir/slices/old";
    make_path($old, "$old/renders");
    open my $fh, '>:raw', "$old/job.json" or die $!;
    (my $txt = $jobtxt) =~ s/plate/old/g;
    print $fh $txt; close $fh;
    ($rc, $j) = run_cli('plan', '--job', $old, '--orient', 'auto', '--supports', 'none');
    is $rc, 0, 'a job.json with the raw UTF-8 name plans' or diag explain $j;
}

# a scene file with a non-ASCII part path (relative to the scene) and the invalid-UTF-8 name refusal
{
    my $scene = "$dir/scene.json";
    open my $sh, '>:raw', $scene or die $!;
    print $sh qq({"parts":[{"stl":"b\xc3\xa9.stl","name":"lid"}]});
    close $sh;
    ($rc, $j) = run_cli('inspect', '--scene', $scene, '--name', 'scn', '--dir', "$dir/slices", '--top', '3');
    is $rc, 0, 'inspect --scene with a non-ASCII part path' or diag explain $j;
    like $j->{parts}[0]{stl}, qr/b\x{e9}\.stl\z/, 'scene: the part path as text';
    ($rc, $j) = run_cli('plan', '--job', "$dir/slices/scn", '--orient', 'auto', '--supports', 'none');
    is $rc, 0, 'plan from the scene job';
    write_stl("$dir/bad\xff.stl", box_tris(0, 0, 0, 20, 20, 2));
    ($rc, $j) = run_cli('inspect', '--stl', "$dir/bad\xff.stl", '--name', 'badn', '--dir', "$dir/slices");
    is $rc, 2, 'an STL name that is not valid UTF-8 is refused';
    is $j->{error}{reason}, 'part 0: the stl file name is not valid UTF-8', '... with the reason';
    ok !-e "$dir/slices/badn", '... and nothing is written';
}


remove_tree($T);
done_testing;
