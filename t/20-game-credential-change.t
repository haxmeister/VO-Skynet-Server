use v5.36;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/lib";
use Skynet::TestWire qw(frame_message has_frame take_message);
use File::Temp qw(tempdir);
use IO::Socket::INET;
use IO::Select;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use POSIX qw(SIGKILL);
use DBI;
use Skynet::Database::Worker;
use Skynet::Server;

my $dir = tempdir(CLEANUP => 1);
my $path = "$dir/credentials.sqlite3";
my $old_password = 'old game password';
my $new_password = 'replacement game password';
my $web_password = 'website owner password';
my $bob_password = 'different game password';
my $bob_web_password = 'different website password';

# Seed managed accounts using trusted database operations before serving clients.
my $worker = Skynet::Database::Worker->new($path);
my $accounts = $worker->{accounts};
my $alice = $accounts->register_managed({
    game_username => 'Alice', game_password => $old_password,
    web_username => 'AliceWeb', web_password => $web_password,
})->{result}{player_id} or BAIL_OUT('Cannot create Alice');
my $bob = $accounts->register_managed({
    game_username => 'Bob', game_password => $bob_password,
    web_username => 'BobWeb', web_password => $bob_web_password,
})->{result}{player_id} or BAIL_OUT('Cannot create Bob');
my $legacy = $accounts->register({
    username => 'Legacy', password => $old_password,
})->{result}{player}{id} or BAIL_OUT('Cannot create legacy player');
my $char = $accounts->login({
    username => 'Alice', password => $old_password, character_name => 'Pilot', vo_character_id => 12345,
})->{result}{character}{id};
my $seed = $worker->{dbh};
$seed->do("INSERT INTO alliances (id, name, admin_character_id) VALUES (5, 'ITO', ?)", undef, $char);
$seed->do('UPDATE characters SET alliance_id = 5 WHERE id = ?', undef, $char);
my ($web_hash) = $seed->selectrow_array(
    'SELECT password_hash FROM player_web_credentials WHERE player_id = ?', undef, $alice,
);
$worker->close;

my $server = Skynet::Server->new(host => '0.0.0.0', port => 0, database_path => $path);
$server->start;

# Pump the event loop while waiting for a bounded test condition.
sub wait_until ($condition, $seconds = 5) {
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + $seconds;
    while (!$condition->()) {
        return 0 if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $server->loop->run_once(10);
    }
    return 1;
}

sub peer () {
    my $socket = IO::Socket::INET->new(
        PeerAddr => '127.0.0.1', PeerPort => $server->port,
        Proto => 'tcp', Timeout => 3,
    ) or BAIL_OUT("Connection failed: $!");
    return { socket => $socket, select => IO::Select->new($socket), input => '', eof => 0 };
}

sub send_messages ($peer, @messages) {
    my $bytes = join '', map { frame_message($_) } @messages;
    my $written = syswrite($peer->{socket}, $bytes);
    die 'Could not send test messages' unless defined($written) && $written == length($bytes);
}

sub read_peer ($peer) {
    return if $peer->{eof} || !$peer->{select}->can_read(0);
    my $n = sysread($peer->{socket}, my $bytes, 4096);
    die 'Read failed' unless defined $n;
    if ($n) { $peer->{input} .= $bytes }
    else { $peer->{eof} = 1 }
}

sub receive ($peer) {
    wait_until(sub {
        read_peer($peer);
        return has_frame($peer->{input}) || $peer->{eof};
    }) or BAIL_OUT('Timed out waiting for game reply');
    BAIL_OUT('Unexpected disconnect') unless has_frame($peer->{input});
    return take_message(\$peer->{input});
}

sub call ($peer, $action, %params) {
    send_messages($peer, { action => $action, %params });
    my $reply = receive($peer);
    is($reply->{action}, $action . '_result', "$action result");
    return $reply;
}

sub login ($peer, $username, $password, %extra) {
    return call($peer, 'account.login', username => $username, password => $password,
        character_name => ($username eq 'Bob' ? 'Bob Pilot' : 'Pilot'),
        vo_character_id => ($username eq 'Bob' ? 23456 : 12345), %extra);
}

sub change_params (%overrides) {
    return {
        player_id => $alice, web_password => $web_password,
        game_username => 'NewAlice', game_password => $new_password, %overrides,
    };
}

sub change (%overrides) {
    my $reply;
    $server->change_game_credentials(change_params(%overrides), sub ($result) { $reply = $result });
    wait_until(sub { $reply }) or BAIL_OUT('Credential change did not respond');
    return $reply;
}

my $game = peer();
my $desktop = peer();
my $other = peer();
my $original = login($game, 'Alice', $old_password, character_name => 'Pilot');
is($original->{character}{id}, $char, 'game character connected');
ok(login($desktop, 'Alice', $old_password)->{ok}, 'second game session connected to same player');
ok(login($other, 'Bob', $bob_password)->{ok}, 'unrelated player connected');

# No network action can call the private worker operation or server method.
send_messages($game,
    { action => 'account.change_game_credentials', %{change_params()} },
    { action => 'private.account.change_game_credentials', %{change_params()} },
    { action => 'system.ping' },
);
is_deeply(receive($game), { action => 'system.pong' }, 'private change actions ignored by game RPC');
ok(!change(web_password => $old_password)->{ok}, 'game password cannot authorize a change');
ok(!change(web_password => $bob_web_password)->{ok}, 'other website owner cannot authorize Alice change');
ok(!change(player_id => $legacy, web_password => $old_password)->{ok}, 'game-only account has no website authority');
ok(!change(game_password => $web_password)->{ok}, 'new game password must differ from website password');
ok(!change(game_username => 'BOB')->{ok}, 'case-insensitive duplicate game username rejected');
ok(!change(game_password => '')->{ok}, 'empty password rejected');
is_deeply(call($game, 'account.status')->{player}, $original->{player}, 'failed changes preserve active game identity');
is_deeply(call($desktop, 'account.status')->{player}, $original->{player}, 'failed changes preserve second game identity');

# Hold a write lock so a game login queued before the change cannot finish
# until both requests are in flight. The worker still handles them in order.
my $lock = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1, PrintError => 0 });
$lock->do('BEGIN IMMEDIATE');
my $late_login = peer();
send_messages($late_login, { action => 'account.login', username => 'Alice',
    password => $old_password, character_name => 'Pilot', vo_character_id => 12345 });
ok(wait_until(sub { $server->database->pending_count > 0 }, 0.6), 'old login is pending')
    or BAIL_OUT('Could not queue old login');

my ($result, $connections_at_reply);
$server->change_game_credentials(change_params(), sub ($reply) {
    $connections_at_reply = $server->connection_count;
    $result = $reply;
});
ok($server->credential_change_pending($alice), 'rotation pending for website owner');
my $overlap;
$server->change_game_credentials(change_params(), sub ($reply) { $overlap = $reply });
ok($overlap && !$overlap->{ok}, 'overlapping rotation rejected');
my $blocked = call($game, 'account.character_list');
is($blocked->{error}, 'Game credentials are being changed; retry', 'new privileged work paused');
is($server->broadcast({ action => 'test.marker' }, player_id => $alice), 0,
    'pending player receives no broadcasts');
send_messages($other, { action => 'system.ping' });
is_deeply(receive($other), { action => 'system.pong' }, 'other client stays responsive');

$lock->do('ROLLBACK');
ok(wait_until(sub { $result }), 'rotation returned') or BAIL_OUT('No rotation result');
is_deeply($result, { ok => 1, result => { player_id => $alice, username => 'NewAlice' } },
    'successful rotation returns identity only');
ok(!$server->credential_change_pending($alice), 'pending change released');
is($connections_at_reply, 1, 'all old sessions removed before success callback');
ok(wait_until(sub {
    read_peer($_) for ($game, $desktop, $late_login);
    return $game->{eof} && $desktop->{eof} && $late_login->{eof};
}), 'both game sessions and login queued before rotation all disconnected');
is(call($other, 'account.status')->{player}{id}, $bob, 'unrelated player still authenticated');

my $replacement = peer();
ok(!login($replacement, 'Alice', $old_password)->{ok}, 'old username and password no longer work');
ok(!login($replacement, 'NewAlice', $old_password)->{ok}, 'old password not accepted with new username');
ok(!login($replacement, 'NewAlice', $web_password)->{ok}, 'website password not accepted by game');
my $new = login($replacement, 'NewAlice', $new_password, character_name => 'Pilot');
is($new->{player}{id}, $alice, 'new credentials reuse player ID');
is($new->{character}{id}, $char, 'new credentials preserve character ID');
is_deeply(call($replacement, 'account.character_list')->{characters},
    [{ id => $char, player_id => $alice, name => 'Pilot', vo_character_id => 12345 }], 'character ownership preserved');
is($server->active_character($char)->alliance_id, 5, 'alliance membership preserved');
ok(call($replacement, 'alliance.status')->{ok}, 'public managed login can use alliance RPCs');
my $visible = call($replacement, 'asteroid.summary', scope => 'visible');
is($visible->{scope}, 'visible', 'public managed login can request authorized alliance asteroid data');
is($visible->{alliance_id}, 5, 'visible scope uses trusted alliance');
my $foreign = call($other, 'asteroid.summary', scope => 'visible', player_id => $alice, character_id => $char);
is($foreign->{scope}, 'public', 'remote caller cannot forge another alliance identity');

# Force the caller to time out while a real SQLite write waits for a lock.
# Settlement must still revoke the session after the delayed commit.
$lock->do('BEGIN IMMEDIATE');
my $timed_out;
{
    local $server->database->{timeout} = 0.05;
    $server->change_game_credentials(change_params(game_password => 'third game password'),
        sub ($reply) { $timed_out = $reply });
    ok(wait_until(sub { $timed_out }, 0.6), 'caller times out while worker is busy');
}
is($timed_out->{error}, 'Database request timed out', 'caller sees timeout, not false success');
ok($server->credential_change_pending($alice), 'timed-out change remains pending');
$lock->do('ROLLBACK');
ok(wait_until(sub { !$server->credential_change_pending($alice) }), 'late change settled');
ok(wait_until(sub { read_peer($replacement); $replacement->{eof} }), 'late success revokes active session');
my $final = peer();
ok(!login($final, 'NewAlice', $new_password)->{ok}, 'late change invalidates previous password');
ok(login($final, 'NewAlice', 'third game password')->{ok}, 'late change persisted');
# If the worker dies before confirming the write, fail closed.
# The lock ensures this particular fixture cannot commit before the kill.
$lock->do('BEGIN IMMEDIATE');
my $uncertain;
$server->change_game_credentials(change_params(game_password => 'unconfirmed game password'),
    sub ($reply) { $uncertain = $reply });
kill SIGKILL, $server->database->pid or BAIL_OUT('Cannot stop test worker');
ok(wait_until(sub { $uncertain }), 'worker failure returned to caller');
ok(!$uncertain->{ok}, 'unconfirmed change did not report success');
ok(!$server->credential_change_pending($alice), 'unconfirmed change released pending flag');
ok(wait_until(sub { read_peer($final); $final->{eof} }), 'uncertain outcome revokes affected session');
is(call($other, 'account.status')->{player}{id}, $bob, 'uncertain rotation does not revoke other player');
$lock->do('ROLLBACK');
$lock->disconnect;

$server->stop;
$worker = Skynet::Database::Worker->new($path);
$accounts = $worker->{accounts};
is($worker->{dbh}->selectrow_array(
    'SELECT password_hash FROM player_web_credentials WHERE player_id = ?', undef, $alice,
), $web_hash, 'website hash unchanged by game rotations');
is($accounts->login_web({ username => 'AliceWeb', password => $web_password })->{result}{player_id},
    $alice, 'website ownership retained after restart');
ok(!$accounts->login_web({ username => 'AliceWeb', password => 'third game password' })->{ok},
    'new game password cannot authenticate website');
is($accounts->login({ username => 'NewAlice', password => 'third game password' })->{result}{player}{id},
    $alice, 'new game credentials retained after restart');
$worker->close;

done_testing;
