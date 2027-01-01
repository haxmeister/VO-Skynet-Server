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
my $path = "$dir/removal.sqlite3";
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
my $legacy_retired = attach('OwnerGame', 'Previously Retired', 106)->{result}{character}{id};
$db->do('UPDATE characters SET retired_at = ? WHERE id = ?', undef, time, $legacy_retired);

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
ok($worker->{settings}->set({ player_id => $owner, name => 'show_public_chat', value => 0 })->{ok},
    'account saved preference');

# Recreate the v19 table without AUTOINCREMENT before migration, including
# a previously retired record. No records should be silently deleted.
$db->do('PRAGMA foreign_keys = OFF');
$db->begin_work;
$db->do(q{
    CREATE TABLE characters_v19 (
        id INTEGER PRIMARY KEY,
        player_id INTEGER NOT NULL REFERENCES players(id),
        name TEXT NOT NULL COLLATE NOCASE,
        alliance_id INTEGER REFERENCES alliances(id),
        vo_character_id INTEGER CHECK (vo_character_id IS NULL OR
            (typeof(vo_character_id) = 'integer' AND vo_character_id BETWEEN 1 AND 999999999999999)),
        retired_at INTEGER CHECK (retired_at IS NULL OR
            (typeof(retired_at) = 'integer' AND retired_at > 0 AND alliance_id IS NULL))
    )
});
$db->do('INSERT INTO characters_v19 SELECT id, player_id, name, alliance_id, vo_character_id, retired_at FROM characters');
$db->do('DROP TABLE characters');
$db->do('ALTER TABLE characters_v19 RENAME TO characters');
$db->do('CREATE INDEX characters_alliance_id ON characters(alliance_id)');
$db->do('CREATE INDEX characters_name ON characters(name)');
$db->do('CREATE UNIQUE INDEX characters_vo_id ON characters(vo_character_id)');
$db->do('CREATE UNIQUE INDEX characters_legacy_name ON characters(player_id, name) WHERE vo_character_id IS NULL AND retired_at IS NULL');
$db->do('DROP TABLE alliance_asteroid_offers');
$db->do('PRAGMA user_version = 19');
$db->commit;
$db->do('PRAGMA foreign_keys = ON');
$worker->close;
$worker = Skynet::Database::Worker->new($path);
$db = $worker->{dbh};
$accounts = $worker->{accounts};
$alliances = $worker->{alliances};
is($db->selectrow_array('PRAGMA user_version'), 23, 'v19 migrated to 23');
is($db->selectrow_array('SELECT retired_at FROM characters WHERE id = ?', undef, $member), undef, 'existing character remains active');
ok($db->selectrow_array('SELECT retired_at FROM characters WHERE id = ?', undef, $legacy_retired) > 0, 'previously retired record retained for explicit removal');
is($db->selectrow_array('SELECT alliance_id FROM characters WHERE id = ?', undef, $member), $alliance, 'migration preserves membership');
is($worker->{settings}->get($identity)->{result}{character}{show_target_standing}, 0, 'migration preserves settings');
is($accounts->admin_remove_character({ player_id => $owner, character_id => $member })->{error},
    'Skynet administrator required', 'ordinary owner cannot remove a character');
is($accounts->admin_remove_character({ player_id => $admin, character_id => $leader })->{error},
    'Transfer alliance administration before removal', 'leader cannot be removed before transfer');
is($accounts->admin_remove_character({ player_id => $admin, character_id => 99999 })->{error},
    'Character not found', 'nonexistent record denied');
# Target standings belong to the permanent VO ID, not to the Skynet row.
my %reader = (player_id => $admin, character_id => $leader, alliance_id => $alliance);
ok($worker->{standings}->set({ %reader, vo_character_id => 102, name => 'Miner',
    standing => 'kos', note => 'Permanent target' })->{ok}, 'set standing for registered VO target');
ok($worker->{standings}->warranty_grant({ %reader, vo_character_id => 102, name => 'Miner',
    duration_seconds => 86400 })->{ok}, 'grant warranty for same target');
my $target_record = $worker->{standings}->get({ %reader, vo_character_id => 102 })->{result}{record};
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
is(web_call('admin_remove_character', $owner_token, { character_id => $member, player_id => $admin })->{error},
    'Skynet administrator required', 'website cannot forge administrator');
ok($server->active_character($member), 'denied removal does not revoke sessions');
is(web_call('admin_remove_character', $token, { character_id => $leader })->{error},
    'Transfer alliance administration before removal', 'website cannot remove alliance leader');
ok(web_call('admin_remove_character', $token, { character_id => $member })->{ok}, 'administrator removes member');
ok(!$server->active_character($member), 'all affected sessions closed before success');
ok(wait_until(sub { read_peer($first); read_peer($second); $first->{eof} && $second->{eof} }),
    'both live game sockets disconnected');
is(call($unrelated, 'account.status')->{character}{id}, $other, 'different character remains logged in');

my $list = web_call('admin_accounts', $token)->{result}{characters};
ok(!grep({ $_->{id} == $member } @$list), 'administrator no longer sees removed record');
ok(grep({ $_->{id} == $legacy_retired && $_->{retired_at} } @$list), 'previously retired record remains visible');
is(web_call('admin_remove_character', $token, { character_id => $member })->{error}, 'Character not found',
    'stale removal ID reports missing record');
is_deeply([map { $_->{id} } @{ web_call('characters', $owner_token)->{result}{characters} }], [$other],
    'ordinary website list excludes removed record');
is_deeply([map { $_->{id} } @{ call($unrelated, 'account.character_list')->{characters} }], [$other],
    'game character list excludes removed record');
is(web_call('settings_get', $owner_token, { character_id => $member })->{error},
    'Character not found on this account', 'removed character settings inaccessible');
is(web_call('alliance_status', $owner_token, { character_id => $member })->{error},
    'Character not found', 'removed character cannot act on website');
is_deeply(web_call('alliance_find_character', $token, { character_id => $leader, name => 'Miner' })->{result}{characters}, [],
    'removed character omitted from invitation search');
is(web_call('alliance_invite', $token, { character_id => $leader, target_character_id => $member })->{error},
    'Target character not found', 'direct invitation to removed character denied');

# Remove the highest old ID before re-creating it, ensuring ID allocation
# cannot recycle even the highest removed record's internal ID.
my $legacy_peer = peer();
is(login_game($legacy_peer, 'Previously Retired', 106)->{error}, 'Character is retired',
    'old retirement remains until explicitly removed');
ok(web_call('admin_remove_character', $token, { character_id => $legacy_retired })->{ok},
    'previously retired record can be permanently removed');
my $legacy_login = login_game($legacy_peer, 'Previously Retired', 106);
ok($legacy_login->{ok}, 'same permanent VO ID returns as a new character');
ok($legacy_login->{character}{id} > $legacy_retired, 'highest removed Skynet ID is not reused');
is($legacy_login->{character}{vo_character_id}, 106, 'new record uses original VO ID');

my $replacement = peer();
my $new_login = login_game($replacement, 'Miner', 102);
ok($new_login->{ok}, 'same VO character can log in after removal');
my $fresh_id = $new_login->{character}{id};
ok($fresh_id > $legacy_retired && $fresh_id != $member, 'new character gets a fresh Skynet ID');
is($new_login->{character}{vo_character_id}, 102, 'original VO ID attached to new record');
my $leader_peer = peer();
ok(call($leader_peer, 'account.login', username => 'AdminGame', password => 'game password',
    character_name => 'Leader', vo_character_id => 101)->{ok}, 'alliance leader logs in');
is_deeply(call($leader_peer, 'standing.get', vo_character_id => 102)->{record}, $target_record,
    'same VO ID retains both standing and warranty after Skynet removal and re-registration');
is(call($leader_peer, 'standing.get', vo_character_id => 105)->{record}, undef,
    'different VO ID has no standing or warranty');

is(web_call('admin_remove_character', $token, { character_id => $member })->{error}, 'Character not found',
    'stale deletion cannot affect replacement record');
is(web_call('alliance_status', $owner_token, { character_id => $fresh_id })->{result}{alliance}, undef,
    'new character does not inherit membership');
is(web_call('settings_get', $owner_token, { character_id => $fresh_id })->{result}{character}{show_target_standing}, 1,
    'new character uses default preference');
is(web_call('settings_get', $owner_token, { character_id => $fresh_id })->{result}{account}{show_public_chat}, 0,
    'account-wide preference retained');
is_deeply(web_call('alliance_invitations', $owner_token, { character_id => $fresh_id })->{result}{invitations}, [],
    'incoming invitations not inherited');
is_deeply(web_call('alliance_invitations', $owner_token, { character_id => $other })->{result}{invitations}, [],
    'outgoing invitations cleared');

# A real SQLite write may outlive the HTTP request. Settlement must still
# disconnect the old character, rather than leaving a removed live session.
my $lock = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1, PrintError => 0 });
$lock->do('BEGIN IMMEDIATE');
my $timed_out;
{
    local $server->database->{timeout} = 0.1;
    $web->admin_remove_character($token, { character_id => $fresh_id }, sub ($reply) { $timed_out = $reply });
    ok(wait_until(sub { $server->character_removal_pending($fresh_id) }, 0.6),
        'authorized removal write in flight') or BAIL_OUT('Cannot pause removed character');
    is($server->broadcast({ action => 'test.marker' }, character_id => $fresh_id), 0,
        'paused character does not receive broadcasts');
    is(call($replacement, 'settings.get')->{error}, 'Character removal pending; retry',
        'paused character cannot submit new privileged work');
    ok(wait_until(sub { $timed_out }, 0.6), 'removal caller times out while write is locked');
}
is($timed_out->{error}, 'Database request timed out', 'timeout reports uncertainty');
ok($server->character_removal_pending($fresh_id), 'timed-out request remains paused');
$lock->do('ROLLBACK');
$lock->disconnect;
ok(wait_until(sub { !$server->character_removal_pending($fresh_id) }), 'late write settled');
ok(wait_until(sub { read_peer($replacement); $replacement->{eof} }), 'late successful removal still revokes session');
ok(!$server->active_character($fresh_id), 'no removed live session after settlement');
$server->stop;

$worker = Skynet::Database::Worker->new($path);
$db = $worker->{dbh};
$accounts = $worker->{accounts};
is_deeply($worker->{standings}->get({ %reader, vo_character_id => 102 })->{result}{record}, $target_record,
    'standing and warranty also survive final removal and restart');
my $same_name = attach('OwnerGame', 'Miner', 105);
ok($same_name->{ok}, 'new character can reuse old display name with a distinct VO ID');
is($worker->{standings}->get({ %reader, vo_character_id => 105 })->{result}{record}, undef,
    'new character with recycled name does not inherit old protection');
ok($worker->{standings}->set({ %reader, vo_character_id => 105, name => 'Miner',
    standing => 'ally', note => 'New target' })->{ok}, 'same display name supports independent record');
is_deeply($worker->{standings}->get({ %reader, vo_character_id => 102 })->{result}{record}, $target_record,
    'old target record remains independent');
is($db->selectrow_array('SELECT count(*) FROM characters WHERE id IN (?, ?, ?)', undef, $member, $legacy_retired, $fresh_id), 0,
    'removed records no longer exist after restart');
is($db->selectrow_array('SELECT count(*) FROM alliance_permissions WHERE character_id = ?', undef, $member), 0,
    'old grants deleted by cascade');
is($db->selectrow_array('SELECT count(*) FROM character_settings WHERE character_id = ?', undef, $member), 0,
    'old character settings deleted by cascade');
is($db->selectrow_array('SELECT count(*) FROM players WHERE id = ?', undef, $owner), 1, 'player account retained');
my $reborn = attach('OwnerGame', 'Miner', 102);
ok($reborn->{ok}, 'same VO ID can log in again after restart');
ok($reborn->{result}{character}{id} > $fresh_id, 'highest removed Skynet ID not recycled after restart');
is_deeply($db->selectall_arrayref('PRAGMA foreign_key_check'), [], 'integrity retained');
$worker->close;
done_testing;
