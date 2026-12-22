#!/usr/bin/perl
# GOO decoder (dev tool): prints the header as JSON, checks every layer checksum and the
# RLE pixel count, and writes a per-layer area CSV to $OUT (default .).
# usage: tools/goo-dump.pl file.goo [layers-to-decode]
use v5.36;
use JSON::PP;

my ($file, $nlayers_decode) = @ARGV;
$nlayers_decode //= 5;
open my $fh, '<:raw', $file or die "$file: $!";
local $/; my $d = <$fh>; close $fh;
my $p = 0;
sub take($n) { my $s = substr($d, $p, $n); $p += $n; $s }
sub str($n)  { my $s = take($n); $s =~ s/\0.*//s; $s }
sub u8  { unpack 'C', take(1) }
sub u16 { unpack 'n', take(2) }
sub u32 { unpack 'N', take(4) }
sub f32 { my $v = unpack 'f>', take(4); 0 + sprintf '%.6g', $v }
sub delim($what) { my $x = take(2); die sprintf("bad delimiter after %s at %d: %s", $what, $p-2, unpack 'H*', $x) unless $x eq "\x0d\x0a" }

my %h;
$h{version} = str(4);
$h{magic} = unpack 'H*', take(8);
$h{software} = str(32); $h{software_version} = str(24); $h{created} = str(24);
$h{printer_name} = str(32); $h{printer_type} = str(32); $h{profile} = str(32);
$h{aa_level} = u16(); $h{grey_level} = u16(); $h{blur_level} = u16();
$h{small_preview_off} = $p; take(116*116*2); delim('small preview');
$h{big_preview_off} = $p; take(290*290*2); delim('big preview');
my @f = (
  [total_layers=>'u32'],[x_res=>'u16'],[y_res=>'u16'],[x_mirror=>'u8'],[y_mirror=>'u8'],
  [x_size_mm=>'f32'],[y_size_mm=>'f32'],[z_size_mm=>'f32'],[layer_mm=>'f32'],[exposure_s=>'f32'],
  [exposure_delay_mode=>'u8'],[turn_off_s=>'f32'],
  [bottom_before_lift_s=>'f32'],[bottom_after_lift_s=>'f32'],[bottom_after_retract_s=>'f32'],
  [before_lift_s=>'f32'],[after_lift_s=>'f32'],[after_retract_s=>'f32'],
  [bottom_exposure_s=>'f32'],[bottom_layers=>'u32'],
  [bottom_lift_mm=>'f32'],[bottom_lift_speed=>'f32'],[lift_mm=>'f32'],[lift_speed=>'f32'],
  [bottom_retract_mm=>'f32'],[bottom_retract_speed=>'f32'],[retract_mm=>'f32'],[retract_speed=>'f32'],
  [bottom_lift2_mm=>'f32'],[bottom_lift2_speed=>'f32'],[lift2_mm=>'f32'],[lift2_speed=>'f32'],
  [bottom_retract2_mm=>'f32'],[bottom_retract2_speed=>'f32'],[retract2_mm=>'f32'],[retract2_speed=>'f32'],
  [bottom_pwm=>'u16'],[pwm=>'u16'],[advance_mode=>'u8'],[print_time_s=>'u32'],
  [volume_ml=>'f32'],[weight_g=>'f32'],[price=>'f32'],[price_unit=>'s8'],
  [layer_content_offset=>'u32'],[grayscale_level=>'u8'],[transition_layers=>'u16'],
);
my %rd = (u8=>\&u8, u16=>\&u16, u32=>\&u32, f32=>\&f32, s8=>sub{str(8)});
for (@f) { my ($k,$t) = @$_; $h{$k} = $rd{$t}->() }
$h{header_end} = $p;
my $W = $h{x_res}; my $H = $h{y_res}; my $NPX = $W*$H;
$p = $h{layer_content_offset};

my @lf = ([pause=>'u16'],[pause_z=>'f32'],[z=>'f32'],[exposure_s=>'f32'],[off_s=>'f32'],
  [before_lift_s=>'f32'],[after_lift_s=>'f32'],[after_retract_s=>'f32'],
  [lift_mm=>'f32'],[lift_speed=>'f32'],[lift2_mm=>'f32'],[lift2_speed=>'f32'],
  [retract_mm=>'f32'],[retract_speed=>'f32'],[retract2_mm=>'f32'],[retract2_speed=>'f32'],[pwm=>'u16']);

my (@layers, %paramsets, %types);
for my $i (0 .. $h{total_layers}-1) {
  my %l; for (@lf) { my ($k,$t)=@$_; $l{$k} = $rd{$t}->() }
  delim("layer $i def");
  my $size = u32();
  my $off = $p; my $blob = take($size); delim("layer $i data");
  my $key = join ',', map { "$_->[0]=$l{$_->[0]}" } grep { $_->[0] ne 'z' } @lf;
  push @{$paramsets{$key}}, $i;
  $l{size} = $size;
  # checksum + RLE decode
  die "layer $i: data does not start with 0x55" unless ord($blob) == 0x55;
  my $body = substr($blob, 1, $size-2); my $ck = ord substr($blob, -1);
  my $sum = 0; $sum += $_ for unpack 'C*', $body; my $calc = (~$sum) & 0xFF;
  $l{checksum_ok} = $calc == $ck ? 1 : 0;
  if ($i < $nlayers_decode || $i % 200 == 0 || $i == $h{total_layers}-1) {
    my ($n, $lit, $prev, $q, $grey) = (0, 0, 0, 0, 0);
    my @b = unpack 'C*', $body; my $nb = @b;
    while ($q < $nb) {
      my $b0 = $b[$q++]; my $t = $b0 >> 6; $types{$t}++;
      my ($val, $len);
      if ($t == 2) { # diff
        my $sub = ($b0 >> 4) & 3; my $diff = $b0 & 0xF;
        $val = ($sub & 2) ? $prev - $diff : $prev + $diff;   # guess: bit5 = negative
        $len = ($sub & 1) ? $b[$q++] : 1;                   # guess: bit4 = run length byte follows
      } else {
        $val = $t == 0 ? 0 : $t == 3 ? 255 : $b[$q++];
        my $ls = ($b0 >> 4) & 3; my $hi = 0;
        for (1..$ls) { $hi = ($hi << 8) | $b[$q++] }
        $len = ($hi << 4) | ($b0 & 0xF);
      }
      $lit += $len if $val; $grey += $len if $val && $val != 255;
      $n += $len; $prev = $val;
    }
    $l{decoded_px} = $n; $l{px_ok} = $n == $NPX ? 1 : 0;
    $l{lit_px} = $lit; $l{grey_px} = $grey;
  }
  push @layers, \%l;
}
$h{trailer} = unpack 'H*', take(11);
$h{bytes_left} = length($d) - $p;

my $J = JSON::PP->new->canonical->pretty;
print $J->encode(\%h);
say "layers: ", scalar @layers;
say "checksum ok: ", scalar(grep { $_->{checksum_ok} } @layers), "/", scalar @layers;
say "rle chunk types seen: ", join ' ', map { "$_=$types{$_}" } sort keys %types;
for my $k (sort { $paramsets{$a}[0] <=> $paramsets{$b}[0] } keys %paramsets) {
  my $ids = $paramsets{$k};
  say "param set for layers $ids->[0]..$ids->[-1] (", scalar(@$ids), " layers): $k";
}
for my $i (0..4, 5, 6, 7, 8, 9, 10, 200, 400, 600, $#layers) {
  next if $i > $#layers; my $l = $layers[$i];
  say sprintf "L%-4d z=%-7s exp=%-5s size=%-7d px_ok=%s lit=%s grey=%s", $i, $l->{z}, $l->{exposure_s}, $l->{size},
    $l->{px_ok} // '-', $l->{lit_px} // '-', $l->{grey_px} // '-';
}
my @dz; for my $i (1..$#layers) { push @dz, sprintf '%.4f', $layers[$i]{z} - $layers[$i-1]{z} }
my %dzc; $dzc{$_}++ for @dz; say "z steps: ", join ' ', map { "$_ x$dzc{$_}" } sort keys %dzc;
say "first z: $layers[0]{z}, last z: $layers[-1]{z}";
my @dec = grep { defined $layers[$_]{px_ok} } 0..$#layers;
my $bad = grep { !$layers[$_]{px_ok} } @dec;
say "decoded layers: ", scalar(@dec), "/", scalar(@layers), ", wrong pixel count: $bad";
if (@dec < @layers) {
  say "area/volume stats skipped: only sampled layers decoded (pass a layer count >= ", scalar(@layers), " as 2nd arg to decode all)";
} else {
  my $pxa = ($h{x_size_mm}/$W) * ($h{y_size_mm}/$H);
  my $vol = 0; open my $csv, '>', ($ENV{OUT} // ".") . "/areas.csv" or die "areas.csv: $!"; say $csv "layer,z,area_mm2,grey_px";
  for my $i (0..$#layers) { my $a = $layers[$i]{lit_px} * $pxa; $vol += $a * $h{layer_mm}; say $csv "$i,$layers[$i]{z},", sprintf('%.2f',$a), ",$layers[$i]{grey_px}" }
  say sprintf "pixel %.4f x %.4f mm, volume from pixels (binary lit) %.1f mm3", $h{x_size_mm}/$W, $h{y_size_mm}/$H, $vol;
  my @big = sort { $layers[$b]{lit_px} <=> $layers[$a]{lit_px} } 0..$#layers;
  say "max area layer $big[0]: ", sprintf('%.0f mm2', $layers[$big[0]]{lit_px}*$pxa);
  my ($maxjump, $at) = (0, 0); for my $i (1..$#layers) { my $j = ($layers[$i]{lit_px}-$layers[$i-1]{lit_px})*$pxa; ($maxjump,$at)=($j,$i) if $j > $maxjump }
  say sprintf "max area increase between layers: %.1f mm2 at layer %d", $maxjump, $at;
}
