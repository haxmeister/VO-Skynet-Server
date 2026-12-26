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
# Exercise account RPCs through the same desktop transport as the GUI.
sub account_request ($action, %fields) {
    my $expected = @received + 1;
    $client->send_message({ action => "account.$action", %fields });
    ok(wait_until(sub { @received == $expected }), "$action desktop reply")
        or BAIL_OUT('Desktop account request timed out');
    my $reply = $received[-1][0];
    is($reply->{action}, "account.${action}_result", "$action response decoded");
    return $reply;
}

my %credentials = (username => 'TestDesktop', password => 'p');
my $registration = account_request('register', %credentials);
ok($registration->{ok} && $registration->{player}, 'desktop registration logs in');
ok(account_request('logout')->{ok}, 'logout before simulated game login');
my $simulated_game = account_request('login', %credentials, character_name => 'Test Pilot!');
ok($simulated_game->{ok}, 'simulated game logged in');
my $character = $simulated_game->{character};
ok($character->{id}, 'game login created and selected a character');
ok(account_request('logout')->{ok}, 'simulated game logged out');
my $second_login = account_request('login', %credentials, character_name => 'Test Pilot Two');
ok($second_login->{ok}, 'simulator can change current game character on a new login');
my $second_character = $second_login->{character};
isnt($second_character->{id}, $character->{id}, 'second game login adds separate character');
ok(account_request('logout')->{ok}, 'second simulated game logged out');
my $logged_in = account_request('login', %credentials);
ok($logged_in->{ok}, 'desktop logged in without selecting or creating a character');
ok(!defined $logged_in->{character}, 'desktop starts with no character');
unlike($received[-1][1], qr/password/, 'login reply contains no password field');
my $listed = account_request('character_list')->{characters};
is_deeply([sort { $a->{id} <=> $b->{id} } @$listed], [$character, $second_character],
    'desktop lists both simulated game characters');
is_deeply(account_request('character_select', character_id => $character->{id})->{character},
    $character, 'desktop selects a character');
$client->send_message({ action => 'alliance.create', name => 'Desktop Alliance' });
ok(wait_until(sub { $received[-1][0]{action} eq 'alliance.create_result' }), 'desktop receives alliance creation result');
is($received[-1][0]{alliance}{role}, 'administrator', 'desktop selected character becomes administrator');
$client->send_message({ action => 'alliance.status' });
ok(wait_until(sub { $received[-1][0]{action} eq 'alliance.status_result' }), 'desktop receives alliance status');
is($received[-1][0]{members}[0]{id}, $character->{id}, 'desktop sees alliance member');
ok(account_request('logout')->{ok}, 'desktop logged out');

$client->close;
ok(wait_until(sub { $closed && !$server->connection_count }), 'both ends closed');
$server->stop;
done_testing;
