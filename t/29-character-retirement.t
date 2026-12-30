use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib";
use Skynet::TestWire qw(frame_message has_frame take_message);
use IO::Socket::INET;
use IO::Select;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use DBI;
use Skynet::Database::Worker;
use Skynet::Server;

my $dir = tempdir(CLEANUP => 1);
my $path = "$dir/retirement.sqlite3";
my $worker = Skynet::Database::Worker->new($path);
my $db = $worker->{dbh};
my $accounts = $worker->{accounts};
my $alliances = $worker->{alliances};

sub signup ($web, $game) {
    my $reply = $accounts->register_managed({
        web_username => $web, web_password => 'website password',
        game_username => $game, game_password => 'game password',
    });
    ok($reply->{ok}, "registered $web") or BAIL_OUT('Cannot make test account');
    return $reply->{result}{player_id};
}
sub attach ($username, $name, $vo_id) {
    return $accounts->login({
        username => $username, password => 'game password',
        character_name => $name, vo_character_id => $vo_id,
    });
}
my $admin = signup('AdminWeb', 'AdminGame');
my $owner = signup('OwnerWeb', 'OwnerGame');
$db->do('UPDATE player_web_credentials SET is_admin = 1 WHERE player_id = ?', undef, $admin);
my $leader = attach('AdminGame', 'Leader', 101)->{result}{character}{id};
my $member = attach('OwnerGame', 'Miner', 102)->{result}{character}{id};
my $other = attach('OwnerGame', 'Other Pilot', 103)->{result}{character}{id};
my $third = attach('AdminGame', 'Other Leader', 104)->{result}{character}{id};
my $identity = { player_id => $owner, character_id => $member };
my $alliance = $alliances->create({ player_id => $admin, character_id => $leader, name => 'Test Alliance' })->{result}{alliance}{id};
my $invitation = $alliances->invite({ player_id => $admin, character_id => $leader, target_character_id => $member });
ok($invitation->{ok}, 'member invited');
ok($alliances->accept({ %$identity, invitation_id => $invitation->{result}{invitation}{id} })->{ok}, 'member joined');
ok($alliances->permission_grant({ player_id => $admin, character_id => $leader,
    target_character_id => $member, permission => 'invite' })->{ok}, 'member granted invite authority');
ok($alliances->invite({ %$identity, target_character_id => $other })->{ok}, 'outgoing invitation created');
ok($alliances->create({ player_id => $admin, character_id => $third, name => 'Other Alliance' })->{ok}, 'other alliance created');
ok($alliances->invite({ player_id => $admin, character_id => $third, target_character_id => $member })->{ok}, 'incoming invitation created');
ok($worker->{settings}->set({ %$identity, name => 'show_target_standing', value => 0 })->{ok}, 'character saved preference');

# Recreate the v18 schema before migration, keeping existing relationships.
$db->do('DROP INDEX characters_legacy_name');
$db->do('ALTER TABLE characters DROP COLUMN retired_at');
$db->do('CREATE UNIQUE INDEX characters_legacy_name ON characters(player_id, name) WHERE vo_character_id IS NULL');
$db->do('PRAGMA user_version = 18');
$worker->close;
$worker = Skynet::Database::Worker->new($path);
$db = $worker->{dbh};
$accounts = $worker->{accounts};
$alliances = $worker->{alliances};
is($db->selectrow_array('PRAGMA user_version'), 19, 'v18 migrated to 19');
is($db->selectrow_array('SELECT retired_at FROM characters WHERE id = ?', undef, $member), undef, 'existing character remains active');
is($db->selectrow_array('SELECT alliance_id FROM characters WHERE id = ?', undef, $member), $alliance, 'migration preserves membership');
is($worker->{settings}->get($identity)->{result}{character}{show_target_standing}, 0, 'migration preserves settings');
is($accounts->admin_retire_character({ player_id => $owner, character_id => $member })->{error},
    'Skynet administrator required', 'ordinary owner cannot retire a character');
is($accounts->admin_retire_character({ player_id => $admin, character_id => $leader })->{error},
    'Transfer alliance administration before retirement', 'leader cannot be retired before transfer');
is($accounts->admin_retire_character({ player_id => $admin, character_id => 99999 })->{error},
    'Character not found', 'nonexistent record denied');
$worker->close;

# Real public game sessions and the private website backend share the worker.
my $server = Skynet::Server->new(host => '0.0.0.0', port => 0, database_path => $path);
$server->start;
my $web = $server->web_accounts;
sub wait_until ($condition, $seconds = 5) {
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + $seconds;
    while (!$condition->()) {
        return 0 if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $server->loop->run_once(10);
    }
    return 1;
}
sub web_call ($method, @args) {
    my $reply;
    $web->$method(@args, sub ($result) { $reply = $result });
    wait_until(sub { $reply }) or BAIL_OUT("No $method response");
    return $reply;
}
sub peer () {
    my $socket = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $server->port,
        Proto => 'tcp', Timeout => 3) or BAIL_OUT("Connection failed: $!");
    return { socket => $socket, select => IO::Select->new($socket), input => '', eof => 0 };
}
sub read_peer ($peer) {
    return if $peer->{eof} || !$peer->{select}->can_read(0);
    my $n = sysread($peer->{socket}, my $bytes, 4096);
    die 'Read failed' unless defined $n;
    if ($n) { $peer->{input} .= $bytes }
    else { $peer->{eof} = 1 }
}
sub call ($peer, $action, %params) {
    my $bytes = frame_message({ action => $action, %params });
    is(syswrite($peer->{socket}, $bytes), length($bytes), "$action sent");
    wait_until(sub { read_peer($peer); has_frame($peer->{input}) || $peer->{eof} })
        or BAIL_OUT("No $action response");
    BAIL_OUT('Unexpected disconnect') unless has_frame($peer->{input});
    return take_message(\$peer->{input});
}
sub login_game ($peer, $name, $vo) {
    return call($peer, 'account.login', username => 'OwnerGame', password => 'game password',
        character_name => $name, vo_character_id => $vo);
}
my $token = web_call('login', { username => 'AdminWeb', password => 'website password' })->{session_token};
my $owner_token = web_call('login', { username => 'OwnerWeb', password => 'website password' })->{session_token};
ok($token && $owner_token, 'website sessions established');
my $first = peer();
my $second = peer();
my $unrelated = peer();
is(login_game($first, 'Miner', 102)->{character}{id}, $member, 'first member game session');
is(login_game($second, 'Miner', 102)->{character}{id}, $member, 'second member game session');
is(login_game($unrelated, 'Other Pilot', 103)->{character}{id}, $other, 'same-account unrelated character session');
is(web_call('admin_retire_character', $owner_token, { character_id => $member, player_id => $admin })->{error},
    'Skynet administrator required', 'website cannot forge administrator');
ok($server->active_character($member), 'denied retirement does not revoke sessions');
is(web_call('admin_retire_character', $token, { character_id => $leader })->{error},
    'Transfer alliance administration before retirement', 'website cannot retire alliance leader');
ok(web_call('admin_retire_character', $token, { character_id => $member })->{ok}, 'administrator retires member');
ok(!$server->active_character($member), 'all affected sessions closed before success');
ok(wait_until(sub { read_peer($first); read_peer($second); $first->{eof} && $second->{eof} }),
    'both live game sockets disconnected');
is(call($unrelated, 'account.status')->{character}{id}, $other, 'different character remains logged in');

my $list = web_call('admin_accounts', $token)->{result}{characters};
my ($retired) = grep { $_->{id} == $member } @$list;
ok($retired->{retired_at} > 0, 'administrator sees retirement timestamp');
is($retired->{vo_character_id}, 102, 'permanent ID retained');
ok(web_call('admin_retire_character', $token, { character_id => $member })->{ok}, 'repeated retire is harmless');
my ($after) = grep { $_->{id} == $member } @{ web_call('admin_accounts', $token)->{result}{characters} };
is($after->{retired_at}, $retired->{retired_at}, 'repeat does not overwrite retirement time');
is_deeply([map { $_->{id} } @{ web_call('characters', $owner_token)->{result}{characters} }], [$other],
    'ordinary website list excludes retired record');
is_deeply([map { $_->{id} } @{ call($unrelated, 'account.character_list')->{characters} }], [$other],
    'game character list excludes retired record');
is(web_call('settings_get', $owner_token, { character_id => $member })->{error},
    'Character not found on this account', 'retired settings inaccessible until restore');
is(web_call('alliance_status', $owner_token, { character_id => $member })->{error},
    'Character not found', 'retired character cannot act on website');
is_deeply(web_call('alliance_find_character', $token, { character_id => $leader, name => 'Miner' })->{result}{characters}, [],
    'retired character omitted from invitation search');
is(web_call('alliance_invite', $token, { character_id => $leader, target_character_id => $member })->{error},
    'Target character not found', 'direct invitation to retired character denied');

my $replacement = peer();
is(login_game($replacement, 'Miner', 102)->{error}, 'Character is retired', 'retired VO ID cannot log in');
my $new_login = login_game($replacement, 'Miner', 105);
ok($new_login->{ok}, 'new VO identity can reuse old name');
isnt($new_login->{character}{id}, $member, 'new record independent of retired identity');
ok(web_call('admin_restore_character', $token, { character_id => $member })->{ok}, 'administrator restores record');
ok(web_call('admin_restore_character', $token, { character_id => $member })->{ok}, 'repeat restore harmless');
my $restored_peer = peer();
is(login_game($restored_peer, 'Miner', 102)->{character}{id}, $member, 'restoration recovers original Skynet ID');
is(web_call('alliance_status', $owner_token, { character_id => $member })->{result}{alliance}, undef,
    'restoration does not restore former membership');
is(web_call('settings_get', $owner_token, { character_id => $member })->{result}{character}{show_target_standing}, 0,
    'original preference preserved');
is_deeply(web_call('alliance_invitations', $owner_token, { character_id => $member })->{result}{invitations}, [],
    'incoming invitations not restored');
is_deeply(web_call('alliance_invitations', $owner_token, { character_id => $other })->{result}{invitations}, [],
    'outgoing invitations cleared');
# A real SQLite write may outlive the HTTP request. Settlement must still
# disconnect the character, rather than leaving a retired live session.
my $lock = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1, PrintError => 0 });
$lock->do('BEGIN IMMEDIATE');
my $timed_out;
{
    local $server->database->{timeout} = 0.1;
    $web->admin_retire_character($token, { character_id => $member }, sub ($reply) { $timed_out = $reply });
    ok(wait_until(sub { $server->character_retirement_pending($member) }, 0.6),
        'authorized retirement write in flight') or BAIL_OUT('Cannot pause retiring character');
    is($server->broadcast({ action => 'test.marker' }, character_id => $member), 0,
        'paused character does not receive broadcasts');
    is(call($restored_peer, 'settings.get')->{error}, 'Character retirement change pending; retry',
        'paused character cannot submit new privileged work');
    ok(wait_until(sub { $timed_out }, 0.6), 'retirement caller times out while write is locked');
}
is($timed_out->{error}, 'Database request timed out', 'timeout reports uncertainty');
ok($server->character_retirement_pending($member), 'timed-out request remains paused');
$lock->do('ROLLBACK');
$lock->disconnect;
ok(wait_until(sub { !$server->character_retirement_pending($member) }), 'late write settled');
ok(wait_until(sub { read_peer($restored_peer); $restored_peer->{eof} }), 'late successful retirement still revokes session');
ok(!$server->active_character($member), 'no retired live session after settlement');
$server->stop;

$worker = Skynet::Database::Worker->new($path);
$db = $worker->{dbh};
ok($db->selectrow_array('SELECT retired_at FROM characters WHERE id = ?', undef, $member) > 0, 'late retirement persists across restart');
is($db->selectrow_array('SELECT count(*) FROM alliance_permissions WHERE character_id = ?', undef, $member), 0,
    'old grants removed');
is($db->selectrow_array('SELECT count(*) FROM characters WHERE player_id = ? AND name = ?', undef, $owner, 'Miner'), 2,
    'both independent character records retained');
is_deeply($db->selectall_arrayref('PRAGMA foreign_key_check'), [], 'integrity retained');
$worker->close;
done_testing;
