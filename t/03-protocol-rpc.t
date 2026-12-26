use v5.36;
use utf8;
use Test::More;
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
    while ($pending !~ /\n/) {
        die "Timed out waiting for response\n"
            if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $server->loop->run_once(20);
        if ($select->can_read(0)) {
            my $count = sysread($peer, my $bytes, 4096);
            die "Unexpected socket closure\n" unless $count;
            $pending .= $bytes;
        }
    }
    $pending =~ s/\A([^\n]*)\n//;
    return Skynet::Protocol::decode($1);
}

my $pong = { action => 'system.pong' };
syswrite($peer, '{"action":"system.');
$server->loop->run_for(0.05);
ok(!$select->can_read(0), 'partial frame does not dispatch');
syswrite($peer, "ping\"}\n");
is_deeply(response(), $pong, 'split frame dispatches once');

my $ping = "{\"action\":\"system.ping\"}\n";
syswrite($peer, $ping . $ping);
is_deeply(response(), $pong, 'first combined message');
is_deeply(response(), $pong, 'second combined message');

my @invalid = ('bad json', '[]', '{}', '{"action":[]}', '{"action":null}',
    '{"action":"system.new"}', '{"action":"system.can"}',
    '{"action":"system.rpc_ping"}', '{"action":"unknown.ping"}',
    '{"action":"system::ping"}');
syswrite($peer, join("\n", @invalid) . "\n" . $ping);
is_deeply(response(), $pong, 'invalid messages do not prevent the next valid RPC');
is($pending, '', 'no extra responses');
$server->loop->run_for(0.05);
ok(!$select->can_read(0), 'invalid actions produced no replies');

# A frame larger than the native limit must close only its own connection.
my $large = IO::Socket::INET->new(
    PeerAddr => '127.0.0.1', PeerPort => $port, Proto => 'tcp', Timeout => 3,
) or die "Connect failed: $!";
my $oversize = 'x' x (Skynet::Protocol::MAX_FRAME + 1) . "\n";
my $written = syswrite($large, $oversize);
is($written, length($oversize), 'oversized frame sent');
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
