use v5.36;
use utf8;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/lib";
use Skynet::TestWire qw(frame_message has_frame take_message);
use File::Temp qw(tempdir);
use IO::Socket::INET;
use IO::Select;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use Skynet::Server;
use Skynet::Protocol;

my $directory = tempdir(CLEANUP => 1);
my $path = "$directory/skynet.sqlite3";
my $password = 'x'; # Disposable local test password.
my $first_name = 'Pilot One! (Ä)';
my $second_name = 'Pilot Two?';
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
    my $bytes = join '', map { frame_message($_) } @messages;
    my $written = syswrite($peer->{socket}, $bytes);
    die 'Could not send test messages' unless defined($written) && $written == length($bytes);
}

# Drive the event loop and receive one complete reply with a bounded wait.
sub receive ($peer) {
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 4;
    while (!has_frame($peer->{input})) {
        die "Timed out waiting for account response\n" if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $server->loop->run_once(20);
        if ($peer->{select}->can_read(0)) {
            my $n = sysread($peer->{socket}, my $bytes, 4096);
            die 'Unexpected disconnect' unless $n;
            $peer->{input} .= $bytes;
        }
    }
    return take_message(\$peer->{input});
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
ok(!call($a, 'register', username => 'Alice', password => '')->{ok}, 'reject empty password');
ok(call($a, 'register', username => 'Alice', password => $password)->{ok}, 'account registered');
ok(status($a)->{player}, 'registration logs in automatically');
ok(call($a, 'logout')->{ok}, 'logout before testing duplicate registration');
ok(!call($a, 'register', username => 'ALICE', password => $password)->{ok}, 'case-insensitive duplicate rejected');
my $wrong = call($a, 'login', username => 'alice', password => 'z', character_name => 'Unwanted');
my $missing = login($a, 'nobody');
is($wrong->{error}, $missing->{error}, 'unknown account and bad password have same error');
ok(!$wrong->{ok}, 'bad password rejected');
send_messages($a,
    { action => 'account.login', username => 'alice', password => $password, character_name => $first_name },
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
my $first = $logged_in->{character};
ok($first->{id}, 'game login attaches first character automatically');
is($first->{name}, $first_name, 'game name preserved including punctuation and UTF-8');
is($first->{player_id}, $player->{id}, 'character owner is authenticated account');
isa_ok($server->connection(1)->character, 'Skynet::Character');
ok(!login($a, 'alice')->{ok}, 'cannot silently replace a logged-in identity');
ok(call($a, 'logout')->{ok}, 'game character logs out');
my $rejoin = call($a, 'login', username => 'Alice', password => $password, character_name => $first_name);
is_deeply($rejoin->{character}, $first, 'same game character reuses persistent ID');

my $b = connect_peer();
my $second_login = call($b, 'login', username => 'Alice', password => $password, character_name => $second_name);
is_deeply($second_login->{player}, $player, 'second connection logs in as same player');
my $second = $second_login->{character};
is($second->{name}, $second_name, 'second game login selects its own character');
isnt($second->{id}, $first->{id}, 'different characters have distinct IDs');
is_deeply(call($b, 'character_list')->{characters}, [$first, $second],
    'only the two authenticated game characters are listed; failed login did not add one');
ok(!call($b, 'character_select', character_id => $first->{id})->{ok},
    'game connection cannot switch away from current character');
is_deeply(status($b)->{character}, $second, 'game character remains selected');
my $desktop = connect_peer();
my $desktop_login = login($desktop, 'Alice');
ok($desktop_login->{ok}, 'desktop logs into same account');
ok(!defined $desktop_login->{character}, 'desktop login does not attach or select a character');
send_messages($desktop, { action => 'account.character_create', name => 'Fake Character' },
    { action => 'account.character_list' });
my $list = receive($desktop);
is($list->{action}, 'account.character_list_result', 'old create RPC is gone');
is_deeply($list->{characters}, [$first, $second], 'desktop cannot manually create a character');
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
ok(call($other, 'logout')->{ok}, 'logout before login test');
my $bob = login($other, 'Bob')->{player};
isnt($bob->{id}, $player->{id}, 'different account ID');
is_deeply(call($other, 'character_list', player_id => $player->{id})->{characters}, [],
    'client-supplied owner ID cannot list another account');
ok(!call($other, 'character_select', player_id => $player->{id}, character_id => $first->{id})->{ok},
    'cannot select another account character');
ok(call($other, 'logout')->{ok}, 'other desktop logs out');
my $own = call($other, 'login', username => 'Bob', password => $password,
    character_name => $first_name, player_id => $player->{id})->{character};
is($own->{player_id}, $bob->{id}, 'game login ignores a forged owner ID');
ok(call($other, 'logout')->{ok}, 'other game logs out');
ok(login($other, 'Bob')->{ok}, 'other desktop logs in again');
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
is($dbh->selectrow_array('PRAGMA user_version'), 22, 'v1 database migrated to 22');
is($dbh->selectrow_array('SELECT value FROM development_counter'), 17, 'migration preserves counter');
my $hashes = $dbh->selectcol_arrayref('SELECT password_hash FROM players ORDER BY id');
is(scalar @$hashes, 2, 'two hashed credentials stored');
for my $hash (@$hashes) {
    like($hash, qr/^\$argon2id\$/, 'Argon2id hash stored');
    isnt($hash, $password, 'plaintext password not stored');
}
isnt($hashes->[0], $hashes->[1], 'same password has different salts');
# Provision website ownership while the development server is stopped.
# The existing game account and its password hash are not replaced.
require Skynet::Database::Account;
my $accounts = Skynet::Database::Account->new($dbh);
ok($accounts->provision_web_credentials({
    player_id => $player->{id}, username => 'Alice',
    password => 'separate website test password',
})->{ok}, 'trusted provisioning adds separate website credentials');
$dbh->disconnect;
is((stat($path))[2] & 0777, 0600, 'database file restricted to its owner');

start_server();
my $again = connect_peer();
ok(!login($again, 'Alice', 'separate website test password')->{ok},
    'website password cannot log into the game RPC');
ok(!status($again)->{player}, 'website credentials do not establish game identity');
is_deeply(login($again, 'Alice')->{player}, $player, 'account persists across restart');
is_deeply(call($again, 'character_list')->{characters}, [$first, $second], 'characters persist across restart');
$server->stop;
$dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1 });
$dbh->do('UPDATE characters SET vo_character_id = 12345 WHERE id = ?', undef, $first->{id});
$dbh->disconnect;

# Public listeners authenticate only accounts with website ownership and a VO ID.
start_server('0.0.0.0');
my $remote = connect_peer();
ok(!call($remote, 'register', username => 'Another', password => $password)->{ok},
    'game registration disabled on public listener');
my $unmanaged = call($remote, 'login', username => 'Bob', password => $password, managed_only => 0, character_name => $first_name, vo_character_id => 12345);
is($unmanaged->{error}, 'Invalid username or password', 'unmanaged account cannot bypass public login policy');
ok(!call($remote, 'login', username => 'Alice', password => 'separate website test password', character_name => $first_name, vo_character_id => 12345)->{ok},
    'website password cannot authenticate on public game port');
ok(!call($remote, 'login', username => 'Alice', password => 'x' x 257, character_name => $first_name, vo_character_id => 12345)->{ok}, 'oversized public password rejected');
ok(!status($remote)->{player}, 'failed public logins leave connection unauthenticated');
ok(!call($remote, 'character_list')->{ok}, 'public character list still requires authentication');
is(login($remote, 'Alice')->{error}, 'VO character ID required', 'old name-only protocol cannot log in publicly');
my $public_login = call($remote, 'login', username => 'Alice', password => $password,
    character_name => $first_name, vo_character_id => 12345, faction_id => 1, guild_tag => 'ITO');
is_deeply($public_login->{player}, $player, 'website-linked account logs in publicly');
is_deeply($public_login->{character}, { %$first, vo_character_id => 12345, faction_id => 1, guild_tag => 'ITO' }, 'public identity uses original Skynet record');
is_deeply(call($remote, 'character_list')->{characters}, [{ %$first, vo_character_id => 12345, faction_id => 1, guild_tag => 'ITO' }, $second],
    'public login retains authenticated character access');
is_deeply(status($remote)->{character}, $public_login->{character}, 'live status preserves appearance');
ok(call($remote, 'logout')->{ok}, 'public logout works');
ok(!status($remote)->{player}, 'public logout clears identity');
for my $action (qw(system.database_ping system.counter_read system.counter_increment)) {
    send_messages($remote, { action => $action });
    my $reply = receive($remote);
    is($reply->{error}, 'Development diagnostics require a loopback listener', "$action denied publicly");
}
send_messages($remote, { action => 'system.ping' });
is_deeply(receive($remote), { action => 'system.pong' }, 'public system ping remains available');
$server->stop;

done_testing;
