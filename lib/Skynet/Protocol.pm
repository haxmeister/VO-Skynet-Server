package Skynet::Protocol;

use v5.36;
use JSON::PP;

use constant MAX_FRAME => 65_536;
# Maximum length of a single warranty grant (ten 365-day years).
use constant MAX_WARRANTY_SECONDS => 315_360_000;

# List the ore names accepted by the asteroid search protocol.
sub ore_types () {
    return qw(Aquean Silicate Carbonic Ferric Ishik VanAzek Xithricite
        Lanthanic Denic Pyronic Apicene Pentric Heliocene Sammic);
}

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
