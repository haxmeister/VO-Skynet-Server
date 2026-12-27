package Skynet::TestWire;

use v5.36;
use Exporter 'import';
use Skynet::Protocol;

our @EXPORT_OK = qw(frame_bytes frame_message has_frame has_frames take_frame take_message);

# Test helpers are intentionally independent of the native framer.
sub frame_bytes ($bytes) {
    return pack('N', length($bytes)) . $bytes;
}

sub frame_message ($message) {
    return frame_bytes(Skynet::Protocol::encode($message));
}

sub has_frames ($buffer, $count) {
    my $offset = 0;
    for (1 .. $count) {
        return 0 if length($buffer) - $offset < 4;
        my $length = unpack('N', substr($buffer, $offset, 4));
        die "Unexpected oversized reply" if $length > Skynet::Protocol::MAX_FRAME;
        $offset += 4 + $length;
        return 0 if length($buffer) < $offset;
    }
    return 1;
}

sub has_frame ($buffer) { return has_frames($buffer, 1) }

sub take_frame ($buffer) {
    die "Incomplete test frame" unless has_frame($$buffer);
    my $length = unpack('N', substr($$buffer, 0, 4, ''));
    return substr($$buffer, 0, $length, '');
}

sub take_message ($buffer) { return Skynet::Protocol::decode(take_frame($buffer)) }

1;
