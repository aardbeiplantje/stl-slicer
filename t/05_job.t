use v5.36;
use Test::More;
use lib 'blib/lib', 'blib/arch', 'lib', 't/lib';
use File::Path qw(make_path remove_tree);
use TestSTL qw(box_tris write_stl run_cli);

$ENV{STL2GOO_PROFILES} //= 'profiles';
$ENV{SOURCE_DATE_EPOCH} = 1766400000;
my $T = 't/tmp5'; remove_tree($T); make_path("$T/slices");
write_stl("$T/cup.stl",
    box_tris(0, 0, 0, 20, 20, 2), box_tris(0, 0, 0, 2, 20, 12), box_tris(18, 0, 0, 20, 20, 12),
    box_tris(0, 0, 0, 20, 2, 12), box_tris(0, 18, 0, 20, 20, 12));
write_stl("$T/mushroom.stl", box_tris(8, 8, 0, 12, 12, 8), box_tris(0, 0, 8, 20, 20, 10));
my $J = "$T/slices/plate";

# inspect
my ($rc, $j) = run_cli('inspect', '--stl', "$T/cup.stl", '--stl', "$T/mushroom.stl", '--name', 'plate', '--dir', "$T/slices", '--top', '3');
is $rc, 0, 'inspect' or diag explain $j;
ok -f "$J/job.json" && -f "$J/inspect.json", 'job.json and inspect.json written';
is scalar @{ $j->{parts} }, 2, 'two parts inspected';
is $j->{parts}[0]{best_printable_now}, 'c0', 'cup: upright is best';
is_deeply [map { $_->{id} } grep { $_->{id} eq 'c0' } @{ $j->{parts}[1]{candidates} }], ['c0'], '"as given" is always listed';
ok !(grep { !-f $_ } @{ $j->{files} }), 'all listed renders exist';
($rc, $j) = run_cli('inspect', '--stl', "$T/cup.stl", '--name', '../evil', '--dir', "$T/slices");
is $rc, 2, 'a job name with a path is refused';

# plan: auto, clean, deterministic
($rc, $j) = run_cli('plan', '--job', $J, '--orient', 'auto', '--supports', 'none', '--notes', 'cup upright; mushroom cap-down <script>alert(1)</script>');
is $rc, 0, 'plan auto' or diag explain $j;
ok $j->{clean}, 'plan verifies clean';
like $j->{plan_hash}, qr/\A[0-9a-f]{16}\z/, 'plan_hash';
is_deeply $j->{placed}[1]{rotate}, [180, 0, 0], 'mushroom turned cap-down';
my $hash = $j->{plan_hash};
($rc, my $j2) = run_cli('plan', '--job', $J, '--orient', 'auto', '--supports', 'none', '--notes', 'cup upright; mushroom cap-down <script>alert(1)</script>');
is $j2->{plan_hash}, $hash, 'same choices give the same plan_hash';
{   # --progress: stage lines on stderr, the same result on stdout
    my $pid = open(my $fh, '-|') // die "fork: $!";
    if (!$pid) { open STDERR, '>', "$T/progress.txt" or exit 127; exec $^X, 'bin/stl2goo', 'plan', '--job', $J, '--orient', 'auto', '--supports', 'none', '--notes', 'cup upright; mushroom cap-down <script>alert(1)</script>', '--progress' or exit 127 }
    my $out = do { local $/; <$fh> };
    close $fh;
    is JSON::PP->new->utf8->decode($out)->{plan_hash}, $hash, '--progress: the same plan';
    my @l = do { open my $f, '<', "$T/progress.txt" or die; grep { m/^progress: / } <$f> };
    is_deeply [grep { m/orientation|verify/ } @l], ["progress: part 1/2: orientation\n", "progress: part 2/2: orientation\n", "progress: verify 1/2\n", "progress: verify 2/2\n"],
              '... the stages on stderr' or diag explain \@l;
    ok !(grep { m/\{/ } @l), '... none has a brace (aicli reads the JSON by its braces from the same pipe)';
}
my $html = do { open my $f, '<:raw', "$J/report.html" or die; local $/; <$f> };
like $html, qr/One check before printing/, 'report has the human check';
like $html, qr/&lt;script&gt;alert\(1\)&lt;\/script&gt;/, 'model notes are HTML-escaped';
unlike $html, qr/<script>/, 'no raw script tag';
like $html, qr/model's <b>\+z side<\/b> faces the plate/, 'report says which side goes down';
like $html, qr/data:image\/png;base64,/, 'renders are inlined';

# export: needs the current hash
($rc, $j) = run_cli('export', '--job', $J, '--plan-hash', '0000000000000000');
is $rc, 2, 'export with a wrong hash is refused';
like $j->{error}{reason}, qr/not the current plan/, '... saying why';
($rc, $j) = run_cli('export', '--job', $J);
is $rc, 2, 'export without a hash is refused';
($rc, $j) = run_cli('export', '--job', $J, '--plan-hash', $hash);
is $rc, 0, 'export with the plan hash' or diag explain $j;
ok -f "$J/plate.goo", 'goo written in the job dir';
is_deeply $j->{files}, [$j->{goo}], 'the goo is listed as a file to offer';
($rc, $j) = run_cli('replay', '--job', $J);
is $rc, 0, 'replay';
ok $j->{identical}, 'replay rebuilds the same bytes';

# supports (M4): the mushroom as given gets supports under its cap, and exports
($rc, $j) = run_cli('plan', '--job', $J, '--choices', '{"parts":[{"orient":"c0"},{"orient":"c0"}],"supports":"auto"}');
is $rc, 0, 'plan with the mushroom as given, supports auto';
ok $j->{clean}, '... verifies clean with supports' or diag explain $j->{problems};
my $sp = $j->{placed}[1]{supports};
ok $sp && $sp->{points} > 0, "... $sp->{points} support points" or diag explain $j->{placed}[1];
is $sp->{lift_mm}, 0, '... standing on its stem (no raft)';
is $sp->{by_reason}{base}, 0, '... no base supports when on the plate';
ok !$j->{placed}[0]{supports}, '... the cup gets none';
like $j->{placed}[1]{stl}, qr/prepared_part1\.stl\z/, "... sliced from the prepared part file";
ok !grep({ /needs supports/ } @{ $j->{risks} }), '... no "needs supports" risk left';
my $h2 = $j->{plan_hash};
($rc, my $j3) = run_cli('plan', '--job', $J, '--choices', '{"parts":[{"orient":"c0"},{"orient":"c0"}],"supports":"auto"}');
is $j3->{plan_hash}, $h2, '... the same plan hash again (deterministic supports)';
($rc, $j3) = run_cli('export', '--job', $J, '--plan-hash', $h2);
is $rc, 0, '... exports' or diag explain $j3;
($rc, $j3) = run_cli('replay', '--job', $J);
ok $j3->{identical}, '... replay identical';
{ open my $fh, '>>:raw', "$J/prepared_part1.stl"; print $fh "x"; close $fh }
($rc, $j3) = run_cli('export', '--job', $J, '--plan-hash', $h2);
is $rc, 2, 'a changed supported part file is refused';
like $j3->{error}{reason}, qr/changed since the plan/, '... saying why';

# a plan that does not verify cannot be exported
($rc, $j) = run_cli('plan', '--job', $J, '--choices', '{"parts":[{"orient":"c0"},{"orient":"c0"}],"supports":"none"}');
is $rc, 0, 'plan with the mushroom as given, no supports';
ok !$j->{clean}, '... does not verify';
like join(' ', @{ $j->{problems} }), qr/part 1 needs supports/, '... the mushroom needs supports';
($rc, $j) = run_cli('export', '--job', $J, '--plan-hash', $j->{plan_hash});
is $rc, 2, 'export of an unverified plan is refused';
like $j->{error}{reason}, qr/did not verify clean/, '... saying why';
($rc, $j) = run_cli('plan', '--job', $J, '--choices', '{"parts":[{"orient":"c0"},{"orient":"c0"}],"supports":"presupported"}');
ok $j->{clean}, 'presupported: the plan verifies (the supports are in the mesh)';

# refusals
($rc, $j) = run_cli('plan', '--job', $J, '--hollow', 'maybe');
is $rc, 2, 'hollow must be auto, yes or no';
($rc, $j) = run_cli('plan', '--job', $J, '--choices', '{"lattice":"dense"}');
is $rc, 2, 'lattice must be auto, yes or no';
is_deeply $j->{error}{options}, [qw(auto yes no)], '... with the options';
($rc, $j) = run_cli('plan', '--job', $J, '--choices', '{"layout":"tight"}');
is $rc, 2, 'unknown plan key is refused';
is_deeply $j->{error}{options}, [qw(gap_mm hollow lattice notes parts supports)], '... with the valid keys';
($rc, $j) = run_cli('plan', '--job', $J, '--choices', '{"parts":[{"orient":"c1","rotate":[0,0,90]}]}');
is $rc, 2, 'unknown part choice key is refused';

# input changed after inspect
write_stl("$T/cup.stl", box_tris(0, 0, 0, 20, 20, 3));
($rc, $j) = run_cli('plan', '--job', $J, '--orient', 'auto');
is $rc, 2, 'a changed stl is refused';
like $j->{error}{reason}, qr/changed since inspect/, '... run inspect again';

remove_tree($T);
done_testing;
