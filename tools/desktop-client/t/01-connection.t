use v5.36;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Skynet::Server;
use Skynet::Desktop::Connection;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);

my $server = Skynet::Server->new(port => 0);
my $port = $server->start;
my ($ready, $closed, @received);

# Use one loop to exercise both ends of the real TCP connection.
my $client = Skynet::Desktop::Connection->connect(
    loop => $server->loop,
    host => '127.0.0.1',
    port => $port,
    data => {
        receive => sub ($message, $bytes) { push @received, [$message, $bytes] },
    },
    on_ready => sub ($connection) { $ready = 1 },
    on_error => sub ($connection, $error) { fail("Unexpected error: $error") },
    on_close => sub ($connection) { $closed = 1 },
);

# Wait for asynchronous events with a bounded test deadline.
sub wait_until ($condition) {
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 3;
    while (!$condition->()) {
        return 0 if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $server->loop->run_once(20);
    }
    return 1;
}

ok(wait_until(sub { $ready }), 'desktop client connected');
$client->send_message({ action => 'system.ping' });
ok(wait_until(sub { @received }), 'desktop client received reply');
is_deeply($received[0][0], { action => 'system.pong' }, 'pong decoded');
is($received[0][1], '{"action":"system.pong"}', 'original frame for inspector');
$client->send_message({ action => 'system.database_ping' });
ok(wait_until(sub { @received == 2 }), 'desktop client received worker reply');
is_deeply($received[1][0], { action => 'system.database_pong', ok => 1 },
    'asynchronous worker RPC responded');
$client->close;
ok(wait_until(sub { $closed && !$server->connection_count }), 'both ends closed');
$server->stop;
done_testing;
