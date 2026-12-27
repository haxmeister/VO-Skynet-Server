use v5.36;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/lib";
use Skynet::TestWire qw(frame_bytes);
use File::Temp qw(tempdir);
use IO::Socket::INET;
use IO::Select;
use Scalar::Util qw(refaddr);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use Skynet::Server;

# Pump the loop until a condition holds or the test times out.
sub wait_until ($loop, $condition) {
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 3;
    while (!$condition->()) {
        return 0 if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $loop->run_once(50);
    }
    return 1;
}

# Open a real TCP client socket on the test port.
sub connect_to ($port) {
    my $socket = IO::Socket::INET->new(
        PeerAddr => '127.0.0.1',
        PeerPort => $port,
        Proto    => 'tcp',
        Timeout  => 3,
    ) or die "Connect failed: $!";
    return $socket;
}

my $directory = tempdir(CLEANUP => 1);
my $server = Skynet::Server->new(port => 0, database_path => "$directory/test.sqlite3");
is($server->connection_count, 0, 'no connections at startup');
ok(!defined $server->port, 'not listening yet');

my $port = $server->start;
ok($port > 0, 'kernel selected a port');
is($server->start, $port, 'start is idempotent');

my $first = connect_to($port);
my $second = connect_to($port);
ok(wait_until($server->loop, sub { $server->connection_count == 2 }),
    'two clients accepted');

my $one = $server->connection(1);
my $two = $server->connection(2);
isa_ok($one, 'Skynet::Connection');
isa_ok($two, 'Skynet::Connection');
is($one->id, 1, 'first connection ID');
is($two->id, 2, 'second connection ID');
isnt(refaddr($one->data), refaddr($two->data), 'separate state hashes');
$one->data->{test} = 123;
ok(!exists $two->data->{test}, 'state changes do not cross connections');
ok(!defined $one->data->{player}, 'connections start unauthenticated');

# Malformed input must not stop the server or other clients.
is(syswrite($first, frame_bytes('hello')), 9, 'malformed framed input sent');
$server->loop->run_once(50);
is($server->connection_count, 2, 'both clients remain active after input');

close $first;
ok(wait_until($server->loop, sub { $server->connection_count == 1 }),
    'EOF removes the closed client');
ok(!defined $server->connection(1), 'closed client is absent from registry');
is($server->connection(2)->id, 2, 'other client stays connected');

my $third = connect_to($port);
ok(wait_until($server->loop, sub { $server->connection_count == 2 }),
    'another client can connect');
is($server->connection(3)->id, 3, 'connection IDs are not reused');

$server->stop;
is($server->connection_count, 0, 'stop removes all clients');
ok(!defined $server->port, 'listener closed');
ok($two->is_closed, 'existing Stream closed');

for my $socket ($second, $third) {
    if (ok(IO::Select->new($socket)->can_read(3), 'peer sees socket closure')) {
        is(sysread($socket, my $bytes, 1), 0, 'peer receives EOF');
    }
    close $socket;
}

$server->stop;
is($server->connection_count, 0, 'repeated stop is harmless');

done_testing;
