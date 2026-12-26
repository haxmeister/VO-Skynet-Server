use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use IO::Socket::INET;
use IO::Select;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use Skynet::Server;
use Skynet::Protocol;

my $directory = tempdir(CLEANUP => 1);
my $path = "$directory/skynet.sqlite3";
my $password = 'development test password';
my $server;

# Start a real server with the same isolated database on a new port.
sub start_server ($host = '127.0.0.1') {
    $server = Skynet::Server->new(host => $host, port => 0, database_path => $path);
    $server->start;
}

# Open a TCP connection and retain its receive buffer independently.
sub connect_peer () {
    my $socket = IO::Socket::INET->new(
        PeerAddr => '127.0.0.1', PeerPort => $server->port, Proto => 'tcp', Timeout => 3,
    ) or BAIL_OUT("Connection failed: $!");
    return { socket => $socket, select => IO::Select->new($socket), input => '' };
}

# Write one or more JSON messages together to exercise request ordering.
sub send_messages ($peer, @messages) {
    my $bytes = join '', map { Skynet::Protocol::encode($_) . "\n" } @messages;
    my $written = syswrite($peer->{socket}, $bytes);
    die 'Could not send test messages' unless defined($written) && $written == length($bytes);
}

# Drive the event loop and receive one complete reply with a bounded wait.
sub receive ($peer) {
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 4;
    while ($peer->{input} !~ /\n/) {
        die "Timed out waiting for account response\n" if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $server->loop->run_once(20);
        if ($peer->{select}->can_read(0)) {
            my $n = sysread($peer->{socket}, my $bytes, 4096);
            die 'Unexpected disconnect' unless $n;
            $peer->{input} .= $bytes;
        }
    }
    $peer->{input} =~ s/\A([^\n]*)\n//;
    return Skynet::Protocol::decode($1);
}

# Send an account RPC and verify its response action.
sub call ($peer, $method, %fields) {
    send_messages($peer, { action => "account.$method", %fields });
    my $reply = receive($peer);
    is($reply->{action}, "account.${method}_result", "$method response");
    return $reply;
}

# Login using the test password.
sub login ($peer, $username, $pass = $password) {
    return call($peer, 'login', username => $username, password => $pass);
}

# Return the connection's currently authenticated identity.
sub status ($peer) { return call($peer, 'status') }

# Create a version 1 database to exercise the in-place migration.
require DBI;
{
    my $dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1 });
    $dbh->do('CREATE TABLE development_counter (id INTEGER PRIMARY KEY, value INTEGER NOT NULL)');
    $dbh->do('INSERT INTO development_counter VALUES (1, 17)');
    $dbh->do('PRAGMA application_id = 0x534B594E');
    $dbh->do('PRAGMA user_version = 1');
    $dbh->disconnect;
}
start_server();
my $a = connect_peer();
ok(!status($a)->{player}, 'new connection is unauthenticated');
ok(!call($a, 'character_list')->{ok}, 'character RPC requires login');
ok(!call($a, 'register', username => 'a', password => 'short')->{ok}, 'reject invalid credentials');
ok(call($a, 'register', username => 'Alice', password => $password)->{ok}, 'account registered');
ok(!status($a)->{player}, 'registration does not log in');
ok(!call($a, 'register', username => 'ALICE', password => $password)->{ok}, 'case-insensitive duplicate rejected');
my $wrong = login($a, 'alice', 'incorrect test password');
my $missing = login($a, 'nobody');
is($wrong->{error}, $missing->{error}, 'unknown account and bad password have same error');
ok(!$wrong->{ok}, 'bad password rejected');
send_messages($a,
    { action => 'account.login', username => 'alice', password => $password },
    { action => 'system.ping' },
);
is(receive($a)->{action}, 'system.pong', 'network ping bypasses password verification');
my $logged_in = receive($a);
is($logged_in->{action}, 'account.login_result', 'login response');
ok($logged_in->{ok}, 'valid credentials accepted');
my $player = $logged_in->{player};
is($player->{username}, 'Alice', 'stored username returned');
ok(!exists $player->{password_hash} && !exists $player->{password}, 'no credentials returned');
isa_ok($server->connection(1)->player, 'Skynet::Player');
ok(!$server->connection(1)->character, 'login does not select a character');
ok(!login($a, 'alice')->{ok}, 'cannot silently replace a logged-in identity');
my $first = call($a, 'character_create', name => 'Pilot One')->{character};
my $second = call($a, 'character_create', name => 'Pilot Two')->{character};
ok($first->{id} && $second->{id}, 'two character records created');
is($first->{player_id}, $player->{id}, 'character owner comes from authenticated account');
ok(!call($a, 'character_create', name => 'pilot one')->{ok}, 'duplicate character name on account rejected');
is_deeply(call($a, 'character_list')->{characters}, [$first, $second], 'both characters listed');
is_deeply(call($a, 'character_select', character_id => $first->{id})->{character},
    $first, 'first connection selected Pilot One');
isa_ok($server->connection(1)->character, 'Skynet::Character');

my $b = connect_peer();
is_deeply(login($b, 'Alice')->{player}, $player, 'second connection logs in as same player');
is_deeply(call($b, 'character_select', character_id => $second->{id})->{character},
    $second, 'second connection selects another character');
my $desktop = connect_peer();
ok(login($desktop, 'Alice')->{ok}, 'desktop logs into same account');
is_deeply(call($desktop, 'character_select', character_id => $first->{id})->{character},
    $first, 'desktop can share first character');
is_deeply(status($a)->{character}, $first, 'first game connection still has its character');
is_deeply(status($b)->{character}, $second, 'second game connection still has its character');
is_deeply(call($desktop, 'character_select', character_id => $second->{id})->{character},
    $second, 'desktop switches characters without logging out');
is_deeply(status($a)->{character}, $first, 'switch affects only desktop');
ok(call($desktop, 'logout')->{ok}, 'desktop logout');
ok(!status($desktop)->{player}, 'desktop no longer authenticated');
is_deeply(status($b)->{character}, $second, 'logout leaves other sessions intact');

my $other = connect_peer();
ok(call($other, 'register', username => 'Bob', password => $password)->{ok}, 'another account registered');
my $bob = login($other, 'Bob')->{player};
isnt($bob->{id}, $player->{id}, 'different account ID');
is_deeply(call($other, 'character_list', player_id => $player->{id})->{characters}, [],
    'client-supplied owner ID cannot list another account');
ok(!call($other, 'character_select', player_id => $player->{id}, character_id => $first->{id})->{ok},
    'cannot select another account character');
my $own = call($other, 'character_create', name => 'Pilot One', player_id => $player->{id})->{character};
is($own->{player_id}, $bob->{id}, 'creation ignores a forged owner ID');
is_deeply(call($other, 'character_select', character_id => $own->{id})->{character},
    $own, 'owner can select own character');
ok(!call($other, 'character_select', character_id => $first->{id})->{ok}, 'foreign character still denied');
is_deeply(status($other)->{character}, $own, 'failed selection preserves existing character');

# Logout while a slow login response is outstanding. No stale result may log in again.
send_messages($desktop,
    { action => 'account.login', username => 'Alice', password => $password },
    { action => 'account.logout' },
    { action => 'account.status' },
);
is(receive($desktop)->{action}, 'account.logout_result', 'logout processed while login pending');
my $after_logout = receive($desktop);
is($after_logout->{action}, 'account.status_result', 'status returned before old login result');
ok(!$after_logout->{player}, 'logout removed identity');
my $deadline = clock_gettime(CLOCK_MONOTONIC) + 4;
while ($server->database->pending_count && clock_gettime(CLOCK_MONOTONIC) < $deadline) {
    $server->loop->run_once(20);
}
is($server->database->pending_count, 0, 'stale login callback released');
ok(!$desktop->{select}->can_read(0), 'stale login response not delivered');
ok(login($desktop, 'Alice')->{ok}, 'new login works after cancellation');

close $a->{socket};
$server->loop->run_for(0.05);
is_deeply(status($b)->{character}, $second, 'disconnect does not clear another session');
$server->stop;

# Inspect the migrated database only from the test; the server never opens it.
my $dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1 });
is($dbh->selectrow_array('PRAGMA user_version'), 2, 'v1 database migrated to v2');
is($dbh->selectrow_array('SELECT value FROM development_counter'), 17, 'migration preserves counter');
my $hashes = $dbh->selectcol_arrayref('SELECT password_hash FROM players ORDER BY id');
is(scalar @$hashes, 2, 'two hashed credentials stored');
for my $hash (@$hashes) {
    like($hash, qr/^\$argon2id\$/, 'Argon2id hash stored');
    isnt($hash, $password, 'plaintext password not stored');
}
isnt($hashes->[0], $hashes->[1], 'same password has different salts');
$dbh->disconnect;
is((stat($path))[2] & 0777, 0600, 'database file restricted to its owner');

start_server();
my $again = connect_peer();
is_deeply(login($again, 'Alice')->{player}, $player, 'account persists across restart');
is_deeply(call($again, 'character_list')->{characters}, [$first, $second], 'characters persist across restart');
$server->stop;

# Authentication over non-loopback listeners remains deliberately disabled.
start_server('0.0.0.0');
my $remote = connect_peer();
ok(!login($remote, 'Alice')->{ok}, 'account login rejected on non-loopback listener');
ok(!call($remote, 'register', username => 'Another', password => $password)->{ok},
    'account registration also disabled');
$server->stop;

done_testing;
