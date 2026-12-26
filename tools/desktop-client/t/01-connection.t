use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/../lib";
use Skynet::Server;
use Skynet::Desktop::Connection;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);

my $directory = tempdir(CLEANUP => 1);
my $server = Skynet::Server->new(port => 0, database_path => "$directory/test.sqlite3");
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
$client->send_message({ action => 'system.counter_read' });
ok(wait_until(sub { @received == 3 }), 'desktop client received counter read');
is_deeply($received[2][0], { action => 'system.counter_read_result', ok => 1, value => 0 },
    'initial value is zero');
$client->send_message({ action => 'system.counter_increment' });
ok(wait_until(sub { @received == 4 }), 'desktop client received counter write');
is_deeply($received[3][0], { action => 'system.counter_increment_result', ok => 1, value => 1 },
    'increment is committed by worker');
$client->send_message({ action => 'system.counter_read' });
ok(wait_until(sub { @received == 5 }), 'desktop client received new value');
is($received[4][0]{value}, 1, 'read returns incremented value');
$client->close;
ok(wait_until(sub { $closed && !$server->connection_count }), 'both ends closed');
$server->stop;
done_testing;
