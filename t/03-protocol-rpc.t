use v5.36;
use utf8;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/lib";
use Skynet::TestWire qw(frame_bytes frame_message has_frame take_message);
use File::Temp qw(tempdir);
use IO::Socket::INET;
use IO::Select;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use Skynet::Server;
use Skynet::Protocol;

my $original = { action => 'test.message', text => "Café\nline" };
my $encoded = Skynet::Protocol::encode($original);
ok(!utf8::is_utf8($encoded), 'encoded JSON is bytes');
unlike($encoded, qr/\n/, 'embedded newline is escaped');
is_deeply(Skynet::Protocol::decode($encoded), $original, 'UTF-8 round trip');
for my $bad ('not json', '[]', 'null', '42') {
    ok(!eval { Skynet::Protocol::decode($bad); 1 }, 'reject non-object JSON');
}

my $directory = tempdir(CLEANUP => 1);
my $server = Skynet::Server->new(port => 0, database_path => "$directory/test.sqlite3");
my $port = $server->start;
my $peer = IO::Socket::INET->new(
    PeerAddr => '127.0.0.1', PeerPort => $port, Proto => 'tcp', Timeout => 3,
) or die "Connect failed: $!";
my $select = IO::Select->new($peer);
my $pending = '';

# Pump the real server and read exactly one complete response from the socket.
sub response () {
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 3;
    while (!has_frame($pending)) {
        die "Timed out waiting for response\n"
            if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $server->loop->run_once(20);
        if ($select->can_read(0)) {
            my $count = sysread($peer, my $bytes, 4096);
            die "Unexpected socket closure\n" unless $count;
            $pending .= $bytes;
        }
    }
    return take_message(\$pending);
}

my $pong = { action => 'system.pong' };
my $ping = frame_bytes('{"action":"system.ping"}');
is(unpack('H*', substr($ping, 0, 4)), '00000018', 'four-byte big-endian byte length');
syswrite($peer, substr($ping, 0, 2));
$server->loop->run_for(0.05);
ok(!$select->can_read(0), 'partial header does not dispatch');
syswrite($peer, substr($ping, 2, 8));
$server->loop->run_for(0.05);
ok(!$select->can_read(0), 'partial payload does not dispatch');
syswrite($peer, substr($ping, 10));
is_deeply(response(), $pong, 'split header and payload dispatch once');

# Literal JSON whitespace is legal because the wire has no delimiter.
syswrite($peer, frame_bytes("{\n  \"action\": \"system.ping\"\n}"));
is_deeply(response(), $pong, 'formatted JSON with newlines dispatches once');

# The limit counts payload bytes, not the header.
my $payload = '{"action":"system.ping","padding":""}';
substr($payload, -2, 0, 'x' x (Skynet::Protocol::MAX_FRAME - length($payload)));
my $maximum = frame_bytes($payload);
is(length($maximum), Skynet::Protocol::MAX_FRAME + 4, 'exact maximum payload plus header');
# Write in chunks, pumping the server between writes.
while (length($maximum)) {
    my $piece = substr($maximum, 0, 4096);
    my $n = syswrite($peer, $piece);
    die 'send failed' unless $n;
    substr($maximum, 0, $n, '');
    $server->loop->run_once(0);
}
is_deeply(response(), $pong, 'maximum-sized payload accepted');
syswrite($peer, $ping . $ping);
is_deeply(response(), $pong, 'first combined message');
is_deeply(response(), $pong, 'second combined message');

my @invalid = ('', 'bad json', '[]', '{}', '{"action":[]}', '{"action":null}',
    '{"action":"system.new"}', '{"action":"system.can"}',
    '{"action":"system.rpc_ping"}', '{"action":"unknown.ping"}',
    '{"action":"system::ping"}');
syswrite($peer, join('', map { frame_bytes($_) } @invalid) . $ping);
is_deeply(response(), $pong, 'invalid messages do not prevent the next valid RPC');
is($pending, '', 'no extra responses');
$server->loop->run_for(0.05);
ok(!$select->can_read(0), 'invalid actions produced no replies');

# A frame larger than the native limit must close only its own connection.
my $large = IO::Socket::INET->new(
    PeerAddr => '127.0.0.1', PeerPort => $port, Proto => 'tcp', Timeout => 3,
) or die "Connect failed: $!";
my $oversize = pack('N', Skynet::Protocol::MAX_FRAME + 1);
my $written = syswrite($large, $oversize);
is($written, 4, 'oversized length header sent without payload');
$server->loop->run_for(0.1);
if (ok(IO::Select->new($large)->can_read(1), 'oversized frame closes its connection')) {
    my $count = sysread($large, my $bytes, 1);
    ok(!defined($count) || $count == 0, 'oversized connection has ended');
}
close $large;
syswrite($peer, $ping);
is_deeply(response(), $pong, 'other client remains responsive');

close $peer;
$server->stop;
done_testing;
