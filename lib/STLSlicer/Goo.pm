package STLSlicer::Goo;
# Pure-Perl GOO V3.0 reader (header + layer table), for decode/validation.
use v5.36;

my @HEADER = (
  [version=>'a4'],[magic=>'H16'],[software=>'Z32'],[software_version=>'Z24'],[created=>'Z24'],
  [printer_name=>'Z32'],[printer_type=>'Z32'],[profile=>'Z32'],
  [aa_level=>'n'],[grey_level=>'n'],[blur_level=>'n'],
);
my @PARAMS = (
  [total_layers=>'N'],[x_res=>'n'],[y_res=>'n'],[x_mirror=>'C'],[y_mirror=>'C'],
  [x_size_mm=>'f>'],[y_size_mm=>'f>'],[z_size_mm=>'f>'],[layer_mm=>'f>'],[exposure_s=>'f>'],
  [exposure_delay_mode=>'C'],[turn_off_s=>'f>'],
  [bottom_before_lift_s=>'f>'],[bottom_after_lift_s=>'f>'],[bottom_after_retract_s=>'f>'],
  [before_lift_s=>'f>'],[after_lift_s=>'f>'],[after_retract_s=>'f>'],
  [bottom_exposure_s=>'f>'],[bottom_layers=>'N'],
  [bottom_lift_mm=>'f>'],[bottom_lift_speed=>'f>'],[lift_mm=>'f>'],[lift_speed=>'f>'],
  [bottom_retract_mm=>'f>'],[bottom_retract_speed=>'f>'],[retract_mm=>'f>'],[retract_speed=>'f>'],
  [bottom_lift2_mm=>'f>'],[bottom_lift2_speed=>'f>'],[lift2_mm=>'f>'],[lift2_speed=>'f>'],
  [bottom_retract2_mm=>'f>'],[bottom_retract2_speed=>'f>'],[retract2_mm=>'f>'],[retract2_speed=>'f>'],
  [bottom_pwm=>'n'],[pwm=>'n'],[advance_mode=>'C'],[print_time_s=>'N'],
  [volume=>'f>'],[weight_g=>'f>'],[price=>'f>'],[price_unit=>'Z8'],
  [layer_content_offset=>'N'],[grayscale_level=>'C'],[transition_layers=>'n'],
);
my @LAYER = (
  [pause=>'n'],[pause_z=>'f>'],[z=>'f>'],[exposure_s=>'f>'],[off_s=>'f>'],
  [before_lift_s=>'f>'],[after_lift_s=>'f>'],[after_retract_s=>'f>'],
  [lift_mm=>'f>'],[lift_speed=>'f>'],[lift2_mm=>'f>'],[lift2_speed=>'f>'],
  [retract_mm=>'f>'],[retract_speed=>'f>'],[retract2_mm=>'f>'],[retract2_speed=>'f>'],[pwm=>'n'],
);
my $PREVIEWS = 116*116*2 + 2 + 290*290*2 + 2;

sub _tpl ($f) { join '', map { $_->[1] } @$f }
sub _round ($v) { $v =~ m/\./ ? 0 + sprintf('%.6g', $v) : $v }

# read($path, layers => 1) -> { header => {...}, layers => [ {z, exposure_s, ..., size, checksum_ok} ] }
sub read ($path, %o) {
    open my $fh, '<:raw', $path or die "$path: $!\n";
    local $/; my $d = <$fh>; close $fh;
    die "$path: not a GOO V3.0 file\n" unless length($d) > 195477 && substr($d, 0, 4) eq 'V3.0';
    my %h;
    my @v = unpack _tpl(\@HEADER), $d;
    @h{map { $_->[0] } @HEADER} = @v;
    my $p = 4+8+32+24+24+32+32+32+6 + $PREVIEWS;
    @v = unpack _tpl(\@PARAMS), substr($d, $p);
    @h{map { $_->[0] } @PARAMS} = map { _round($_) } @v;
    my %r = (header => \%h);
    return \%r unless $o{layers};
    my $pos = $h{layer_content_offset}; my $lt = _tpl(\@LAYER);
    my @layers;
    for my $i (1 .. $h{total_layers}) {
        my %l; @l{map { $_->[0] } @LAYER} = map { _round($_) } unpack $lt, substr($d, $pos, 64);
        $pos += 64;
        die "$path: layer $i: bad delimiter\n" unless substr($d, $pos, 2) eq "\r\n";
        my $n = unpack 'N', substr($d, $pos + 2, 4); $pos += 6;
        my $blob = substr($d, $pos, $n); $pos += $n;
        die "$path: layer $i: bad end delimiter\n" unless substr($d, $pos, 2) eq "\r\n";
        $pos += 2;
        my $sum = unpack '%32C*', substr($blob, 1, $n - 2);
        $l{size} = $n;
        $l{checksum_ok} = (ord($blob) == 0x55 && ((~$sum) & 0xFF) == ord(substr($blob, -1))) ? 1 : 0;
        $l{rle} = substr($blob, 1, $n - 2) if $o{rle};
        push @layers, \%l;
    }
    $r{trailer_ok} = substr($d, $pos, 11) eq "\x00\x00\x00\x07\x00\x00\x00\x44\x4c\x50\x00" && $pos + 11 == length $d ? 1 : 0;
    $r{layers} = \@layers;
    return \%r;
}

# decode an RLE stream: returns (pixel count, lit pixel count (>=128), sum of grey/255)
sub rle_stats ($rle) {
    my @b = unpack 'C*', $rle; my ($q, $n, $lit, $cov, $prev) = (0, 0, 0, 0, 0);
    while ($q < @b) {
        my $b0 = $b[$q++]; my $t = $b0 >> 6; my ($v, $len);
        if ($t == 2) { my $s = ($b0 >> 4) & 3; $v = ($s & 2) ? $prev - ($b0 & 15) : $prev + ($b0 & 15); $len = ($s & 1) ? $b[$q++] : 1 }
        else { $v = $t == 0 ? 0 : $t == 3 ? 255 : $b[$q++]; my $hi = 0; $hi = ($hi << 8) | $b[$q++] for 1 .. (($b0 >> 4) & 3); $len = ($hi << 4) | ($b0 & 15) }
        $n += $len; $lit += $len if $v >= 128; $cov += $len * $v / 255; $prev = $v;
    }
    return ($n, $lit, $cov);
}

1;
