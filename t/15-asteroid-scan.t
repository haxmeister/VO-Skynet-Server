use v5.36;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/lib";
use Skynet::TestWire qw(frame_message has_frame take_message);
use File::Temp qw(tempdir);
use IO::Socket::INET;
use IO::Select;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use DBI;
use Crypt::Argon2 qw(argon2id_pass);
use Skynet::Database::Worker;
use Skynet::Server;
use Skynet::Protocol;

# Use a disposable database, never the imported Flyboy database.
my $dir = tempdir(CLEANUP => 1);
my $path = "$dir/scan.sqlite3";
Skynet::Database::Worker->new($path)->close;
my $db = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1, PrintError => 0 });
$db->do('PRAGMA foreign_keys = ON');
my $hash = argon2id_pass('x', '0123456789abcdef', 2, '19M', 1, 32);
$db->do('INSERT INTO players (id, username, password_hash) VALUES (1, ?, ?), (2, ?, ?), (3, ?, ?)',
    undef, 'Founder', $hash, 'Member', $hash, 'Other', $hash);
$db->do(q{INSERT INTO characters (id, player_id, name) VALUES (1, 1, 'Founder'), (2, 2, 'Member'), (3, 3, 'Other'), (4, 2, 'Alt'), (5, 2, 'NoRead')});
$db->do(q{INSERT INTO alliances (id, name, admin_character_id) VALUES (1, 'One', 1), (2, 'Two', 3)});
$db->do('UPDATE characters SET alliance_id=1 WHERE id IN (1,2,5)');
$db->do('UPDATE characters SET alliance_id=2 WHERE id=3');
# Model a v7 database with a member's read grant intact and an old public scan.
$db->do(q{INSERT INTO alliance_permissions VALUES (1, 2, 'asteroid_read')});
$db->do('DROP TABLE alliance_standings');
$db->do('ALTER TABLE alliances DROP COLUMN standing_revision');
$db->do('DROP TABLE player_web_email');
$db->do('DROP TABLE player_web_credentials');
$db->do('DROP TABLE player_settings');
$db->do('DROP TABLE character_settings');
$db->do('DROP INDEX characters_legacy_name');
$db->do('ALTER TABLE characters DROP COLUMN retired_at');
$db->do('DROP INDEX characters_vo_id');
$db->do('ALTER TABLE characters DROP COLUMN vo_character_id');
$db->do('DROP TABLE alliance_asteroid_offers');
$db->do('PRAGMA user_version = 7');
$db->do('INSERT INTO asteroids (id, sector, object_id) VALUES (1, 5, 1)');
$db->do(q{INSERT INTO asteroid_ores VALUES (1, 'Ferric', 80), (1, 'Aquean', 20)});
$db->disconnect;

my $server = Skynet::Server->new(port => 0, database_path => $path);
$server->start;

# Open a TCP peer with independent reply buffering.
sub peer () {
    my $sock = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $server->port,
        Proto => 'tcp', Timeout => 3) or BAIL_OUT("Connection failed: $!");
    return { socket => $sock, select => IO::Select->new($sock), input => '' };
}

# Send an actual RPC and wait for its matching result.
sub call ($peer, $action, %params) {
    my $bytes = frame_message({ action => $action, %params });
    syswrite($peer->{socket}, $bytes) == length($bytes) or die 'send failed';
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 5;
    until (has_frame($peer->{input})) {
        BAIL_OUT("Timeout for $action") if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $server->loop->run_once(20);
        if ($peer->{select}->can_read(0)) {
            my $n = sysread($peer->{socket}, my $buf, 65536);
            BAIL_OUT('peer closed') unless $n;
            $peer->{input} .= $buf;
        }
    }
    my $reply = take_message(\$peer->{input});
    is($reply->{action}, $action . '_result', "$action result");
    return $reply;
}

# Simulate a game login, or a desktop login if no character name is supplied.
sub login ($user, $character = undef) {
    my $p = peer();
    my %game = defined($character) ? (character_name => $character) : ();
    ok(call($p, 'account.login', username => $user, password => 'x', %game)->{ok},
        "$user logged in");
    return $p;
}

# Submit a scan in the test sector with an optional spoofed field.
sub scan ($peer, $object, $ores, %extra) {
    return call($peer, 'asteroid.scan', sector => 5, object_id => $object, ores => $ores, %extra);
}

# Return individual visible asteroid compositions keyed by object ID.
sub rocks ($peer, $scope = 'public') {
    my $reply = call($peer, 'asteroid.search', sector => 5, scope => $scope);
    ok($reply->{ok}, 'search succeeds');
    return { map { $_->{object_id} => $_->{ores} } @{ $reply->{asteroids} } };
}

my $guest = peer();
my $founder = login('Founder', 'Founder');
my $member = login('Member', 'Member');
my $other = login('Other', 'Other');
my $alt = login('Member', 'Alt');
my $no_read = login('Member', 'NoRead');
is_deeply(call($no_read, 'alliance.status')->{alliance}{permissions}, ['asteroid_write', 'presence_read', 'sighting_receive', 'sighting_report', 'standing_read'],
    'v8 migration does not restore a previously revoked read grant');
my $desktop = login('Member');
ok(call($desktop, 'account.character_select', character_id => 2)->{ok}, 'desktop selects member');
is_deeply(call($member, 'alliance.status')->{alliance}{permissions},
    ['asteroid_read', 'asteroid_write', 'presence_read', 'sighting_receive', 'sighting_report', 'standing_read'], 'v7 migration adds default write grant');

ok(!scan($guest, 1, { Ferric => 100 }, player_id => 1, character_id => 1, game_session => 1)->{ok},
    'guest cannot spoof login or game session');
ok(!scan($desktop, 1, { Ferric => 100 }, game_session => 1, character_name => 'Member')->{ok},
    'desktop cannot submit even with a selected character or spoofed game fields');

for my $bad (
    { sector => 0 }, { sector => 'Sol II E-1' }, { sector => undef },
    { object_id => -1 }, { object_id => 2147483648 }, { object_id => undef },
    { ores => {} }, { ores => undef }, { ores => ['Ferric', 100] },
    { ores => { fake_ore => 100 } }, { ores => { Ferric => 100.1 } },
    { ores => { Ferric => -1 } }, { ores => { Ferric => 'NaN' } },
    { ores => { Ferric => undef } }, { ores => { Ferric => 0 } },
    { ores => { Ferric => 80, Aquean => -1 } },
) {
    ok(!scan($member, 1, { Carbonic => 100 }, %$bad)->{ok}, 'invalid scan rejected');
}
is_deeply(rocks($guest), { 1 => { Ferric => 80, Aquean => 20 } }, 'invalid scans do not alter old data');

is_deeply(scan($member, 1, { Carbonic => 100 }), {
    action => 'asteroid.scan_result', ok => 1, sector => 5, object_id => 1, scope => 'public',
}, 'member updates existing public record');
is_deeply(rocks($guest)->{1}, { Carbonic => 100 }, 'old ores replaced, not accumulated');

is_deeply(scan($member, 2, { Ferric => 80, Denic => 20 },
    scope => 'public', alliance_id => 2, character_id => 3, expected_alliance_id => 2), {
    action => 'asteroid.scan_result', ok => 1, sector => 5, object_id => 2,
    scope => 'alliance', alliance_id => 1,
}, 'new record goes to actual alliance, ignores claimed scope and identity');
ok(scan($member, 2, { Ferric => 62.5, Aquean => 37.4 })->{ok}, 'member updates own scan with decimal percentages');
is_deeply(rocks($member, 'visible')->{2}, { Ferric => 62.5, Aquean => 37.4 },
    'private rescan replaces composition without normalizing percentages');
ok(!exists(rocks($guest)->{2}), 'private record absent from public search');

ok(scan($other, 2, { Sammic => 100 })->{ok}, 'other alliance independently discovers same rock');
is_deeply(rocks($other, 'visible')->{2}, { Sammic => 100 }, 'other alliance sees its own scan');
is_deeply(rocks($member, 'visible')->{2}, { Ferric => 62.5, Aquean => 37.4 },
    'other alliance did not change first alliance record');

ok(call($founder, 'alliance.permission_revoke', target_character_id => 2, permission => 'asteroid_read')->{ok},
    'read permission revoked');
ok(scan($member, 3, { Pyronic => 100 })->{ok}, 'write grant independent of read grant');
ok(!exists(rocks($member, 'visible')->{3}), 'no read access despite write access');
ok(call($founder, 'alliance.permission_grant', target_character_id => 2, permission => 'asteroid_read')->{ok},
    'read permission restored');
is_deeply(rocks($member, 'visible')->{3}, { Pyronic => 100 }, 'scan persisted');

ok(call($founder, 'alliance.permission_revoke', target_character_id => 2, permission => 'asteroid_write')->{ok},
    'write permission revoked');
ok(!scan($member, 2, { Ferric => 100 })->{ok}, 'revoked member cannot update alliance record');
ok(!scan($member, 4, { Ferric => 100 }, scope => 'public')->{ok}, 'revoked member cannot create public fallback');
ok(!exists(rocks($guest)->{4}), 'no public fallback was stored');
is_deeply(rocks($member, 'visible')->{2}, { Ferric => 62.5, Aquean => 37.4 }, 'revoked write left private data intact');
ok(scan($member, 1, { Silicate => 100 })->{ok}, 'revoked alliance write still allows public updates');

is(scan($alt, 2, { Ferric => 100 })->{scope}, 'public', 'unaffiliated alternate discovers same rock publicly');
is_deeply(rocks($member, 'visible')->{2}, { Ferric => 100 }, 'public takes precedence over own private record');
is_deeply(rocks($other, 'visible')->{2}, { Ferric => 100 }, 'public takes precedence for other alliance');
ok(scan($member, 2, { Carbonic => 100 })->{ok}, 'all future scans update now-public record even without write grant');
is_deeply(rocks($guest)->{2}, { Carbonic => 100 }, 'new public composition visible to everyone');
my $summary = call($member, 'asteroid.summary', sector => 5, scope => 'visible');
is($summary->{asteroid_count}, 3, 'summary counts public and unique own rocks only');
is($summary->{ores}{Carbonic}{count}, 1, 'summary uses current public composition');
ok(!exists($summary->{ores}{Sammic}) && !exists($summary->{ores}{Ferric}), 'summary hides old private duplicates');
is_deeply(rocks($guest)->{1}, { Silicate => 100 }, 'public update persisted');

$server->stop;
$server = Skynet::Server->new(port => 0, database_path => $path);
$server->start;
$founder = login('Founder', 'Founder');
$member = login('Member', 'Member');
$guest = peer();
is_deeply(call($member, 'alliance.status')->{alliance}{permissions}, ['asteroid_read', 'presence_read', 'sighting_receive', 'sighting_report', 'standing_read'],
    'revoked write grant not restored on restart');
ok(!scan($member, 4, { Ferric => 100 })->{ok}, 'revocation persists after restart');
is_deeply(rocks($guest)->{2}, { Carbonic => 100 }, 'last public scan survives restart');
ok(call($founder, 'alliance.permission_grant', target_character_id => 2, permission => 'asteroid_write')->{ok},
    'administrator restores write permission');
is(scan($member, 4, { Denic => 100 })->{scope}, 'alliance', 'grant permits new alliance scan');
ok(call($founder, 'alliance.remove', target_character_id => 2)->{ok}, 'member removed');
is(scan($member, 6, { Aquean => 100 })->{scope}, 'public', 'now-unaffiliated character creates public scan');
$server->stop;

# Inspect the temporary database and inject a storage failure to exercise rollback.
$db = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1, PrintError => 0 });
is($db->selectrow_array('PRAGMA user_version'), 23, 'version 7 upgraded to 23');
is($db->selectrow_array('SELECT count(*) FROM asteroids WHERE sector=5 AND object_id=2'), 3,
    'private records retained alongside the public one');
is_deeply($db->selectall_arrayref(q{
    SELECT a.alliance_id, o.ore, o.percentage FROM asteroids a
    JOIN asteroid_ores o ON o.asteroid_id=a.id WHERE a.sector=5 AND a.object_id=2
    AND a.alliance_id IS NOT NULL ORDER BY a.alliance_id, o.ore
}), [[1, 'Aquean', 37.4], [1, 'Ferric', 62.5], [2, 'Sammic', 100]],
    'public update did not modify either old private scan');
is_deeply($db->selectall_arrayref('PRAGMA foreign_key_check'), [], 'database integrity preserved');
$db->do(q{
    CREATE TRIGGER fail_scan BEFORE INSERT ON asteroid_ores
    WHEN NEW.ore = 'Ferric' BEGIN SELECT RAISE(ABORT, 'test write failure'); END
});
$db->disconnect;

my $worker = Skynet::Database::Worker->new($path);
my $params = { player_id => 2, character_id => 2, expected_alliance_id => undef,
    sector => 5, object_id => 1, ores => { Aquean => 10, Ferric => 90 } };
ok(!$worker->execute({ id => 1, operation => 'asteroid.scan',
    params => { %$params, expected_alliance_id => 1 } })->{ok},
    'stale membership cannot silently write public data');
ok(!$worker->execute({ id => 2, operation => 'asteroid.scan',
    params => { %$params, player_id => 3 } })->{ok}, 'worker rejects mismatched account and character');
ok(!$worker->execute({ id => 3, operation => 'asteroid.scan', params => $params })->{ok},
    'failed replacement returns a database error');
ok(!$worker->execute({ id => 4, operation => 'asteroid.scan',
    params => { %$params, object_id => 99 } })->{ok}, 'failed new scan rolls back its asteroid row');
my $result = $worker->execute({ id => 5, operation => 'asteroid.search', params => { sector => 5 } });
ok(!grep({ $_->{object_id} == 99 } @{ $result->{result}{asteroids} }), 'no empty asteroid left behind');
my ($rock) = grep { $_->{object_id} == 1 } @{ $result->{result}{asteroids} };
is_deeply($rock->{ores}, { Silicate => 100 }, 'transaction rolls back deletion and partial insertion');
$worker->close;
done_testing;
