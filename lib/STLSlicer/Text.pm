package STLSlicer::Text;
# The text boundary (see AGENTS.md, Text). Inside the program a string is what argv, the file system
# and a read file give: UTF-8 bytes. Text that leaves the program (JSON files, stdout, HTML) is
# characters: chars() decodes it once, and the writer encodes it once. A JSON file read back is
# characters too, and bytes() turns it into bytes once. ASCII is the same in both.
use v5.36;
use Encode ();

# valid($s): is the byte string $s well-formed UTF-8?
sub valid ($s) { return eval { Encode::decode('UTF-8', $s, Encode::FB_CROAK() | Encode::LEAVE_SRC()); 1 } ? 1 : 0 }

# chars($x): a copy of the structure with every byte string (non-ASCII, not flagged) decoded from UTF-8
sub chars ($x) { return _map($x, sub ($s) { utf8::is_utf8($s) || $s !~ /[^\x00-\x7f]/ ? $s : Encode::decode('UTF-8', $s, Encode::FB_DEFAULT()) }) }

# bytes($x): a copy of the structure with every character string encoded to UTF-8 bytes
sub bytes ($x) { return _map($x, sub ($s) { utf8::is_utf8($s) ? Encode::encode('UTF-8', $s) : $s }) }

sub _map ($x, $f) {
    return undef unless defined $x;
    if (ref $x eq 'HASH') { return { map { ($f->($_) => _map($x->{$_}, $f)) } keys %$x } }
    if (ref $x eq 'ARRAY') { return [ map { _map($_, $f) } @$x ] }
    return ref $x ? $x : $f->($x);
}

1;
