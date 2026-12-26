package Skynet::Protocol;

use v5.36;
use JSON::PP;

use constant MAX_FRAME => 65_536;

my $json = JSON::PP->new->utf8->max_depth(32);

# Turn a Perl message hash into UTF-8 JSON bytes without a line delimiter.
sub encode ($message) {
    die "Expected a JSON object\n" unless ref($message) eq 'HASH';
    return $json->encode($message);
}

# Decode one complete JSON frame and require a message object.
sub decode ($bytes) {
    my $message = $json->decode($bytes);
    die "Expected a JSON object\n" unless ref($message) eq 'HASH';
    return $message;
}

1;
