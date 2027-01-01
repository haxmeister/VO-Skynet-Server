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

my $dir = tempdir(CLEANUP => 1);
my $path = "$dir/warranties.sqlite3";
Skynet::Database::Worker->new($path)->close;
my $db = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1, PrintError => 0 });
my $hash = argon2id_pass('x', '0123456789abcdef', 2, '19M', 1, 32);
$db->do('INSERT INTO players (id,username,password_hash) VALUES (1,?,?),(2,?,?),(3,?,?)',
    undef, 'Founder', $hash, 'Member', $hash, 'Other', $hash);
$db->do(q{INSERT INTO characters (id,player_id,name) VALUES
    (1,1,'Founder'),(2,2,'Member'),(3,3,'Other'),(4,2,'Alt'),(5,2,'Desk Only')});
$db->do(q{INSERT INTO alliances (id,name,admin_character_id) VALUES (1,'One',1),(2,'Two',3)});
$db->do('UPDATE characters SET alliance_id=1 WHERE id IN (1,2,5)');
$db->do('UPDATE characters SET alliance_id=2 WHERE id=3');
# Model a version 10 database with standing records, revision, and existing grants.
$db->do(q{INSERT INTO alliance_permissions VALUES (1,2,'standing_read'),(1,2,'standing_write'),(1,5,'standing_read')});
$db->do('DROP TABLE alliance_standings');
$db->do('ALTER TABLE alliances DROP COLUMN standing_revision');
Skynet::Database::Standing->create_schema($db);
$db->do(q{INSERT INTO alliance_standings (alliance_id,name,standing,note) VALUES
    (1,'Visiting Pilot','kos','Existing note'),(2,'Visiting Pilot','ally','Other alliance')});
$db->do('UPDATE alliances SET standing_revision=7 WHERE id=1');
$db->do('DROP TABLE player_web_email');
$db->do('DROP TABLE player_web_credentials');
$db->do('DROP TABLE player_settings');
$db->do('DROP TABLE character_settings');
$db->do('DROP INDEX characters_legacy_name');
$db->do('ALTER TABLE characters DROP COLUMN retired_at');
$db->do('DROP INDEX characters_vo_id');
$db->do('ALTER TABLE characters DROP COLUMN vo_character_id');
$db->do('DROP TABLE alliance_asteroid_offers');
$db->do('PRAGMA user_version=10');
$db->disconnect;

my $server = Skynet::Server->new(port => 0, database_path => $path);
$server->start;

# Open a test TCP connection with separate input and event buffers.
sub peer () {
    my $socket = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $server->port,
        Proto => 'tcp', Timeout => 3) or BAIL_OUT("Connect failed: $!");
    return { socket => $socket, select => IO::Select->new($socket), input => '', events => [] };
}

# Send a complete RPC line.
sub send_rpc ($peer, $action, %params) {
    my $bytes = frame_message({ action => $action, %params });
    syswrite($peer->{socket}, $bytes) == length($bytes) or BAIL_OUT('Send failed');
}

# Read ready bytes without blocking the main server test loop.
sub read_peer ($peer) {
    return unless $peer->{select}->can_read(0);
    my $n = sysread($peer->{socket}, my $chunk, 65536);
    BAIL_OUT('Unexpected disconnect') unless $n;
    $peer->{input} .= $chunk;
}

# Receive a complete JSON message while pumping the real server.
sub receive ($peer) {
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 4;
    until (has_frame($peer->{input})) {
        BAIL_OUT('Timed out waiting for message') if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $server->loop->run_once(10);
        read_peer($peer);
    }
    return take_message(\$peer->{input});
}

# Wait for the requested result, retaining any preceding standing events.
sub call ($peer, $action, %params) {
    send_rpc($peer, $action, %params);
    my $reply;
    while (($reply = receive($peer))->{action} =~ /\Astanding\.(?:changed|invalidated)\z/) {
        push @{ $peer->{events} }, $reply;
    }
    is($reply->{action}, $action . '_result', "$action result");
    return $reply;
}

# Log in as a game character, or select a desktop character by Skynet ID.
sub login ($user, $name = undef, $id = undef) {
    my $p = peer();
    my %game = defined($name) ? (character_name => $name) : ();
    ok(call($p, 'account.login', username => $user, password => 'x', %game)->{ok}, "$user logged in");
    ok(call($p, 'account.character_select', character_id => $id)->{ok}, 'desktop character selected') if defined $id;
    return $p;
}


# Collect one push, regardless of whether it arrived before a result.
sub event ($peer, $label) {
    my $message = shift(@{ $peer->{events} }) // receive($peer);
    is($message->{action}, $label, 'expected push');
    if ($label eq 'standing.changed') {
        ok(defined($message->{server_time}), 'server time included');
    }
    return $message;
}

# Check that no private change was sent to an excluded peer.
sub no_event ($peer, $label) {
    $server->loop->run_for(0.025);
    read_peer($peer);
    is_deeply([$peer->{input}, @{ $peer->{events} }], [''], $label);
}


my $founder = login('Founder', 'Founder');
my $member = login('Member', 'Member');
my $desktop = login('Member', undef, 2);
my $other = login('Other', 'Other');
my $alt = login('Member', 'Alt');
my $guest = peer();

# Obtain each client's current cache so permission changes notify all interested sessions.
my $before = call($founder, 'standing.list');
is($before->{revision}, 8, 'migration invalidates the old name-only collection');
is_deeply($before->{records}, [], 'pre-release name-only records discarded, never assigned to a VO ID');
ok($before->{server_time} > 0, 'list includes server timestamp');
ok(call($member, 'standing.list')->{ok}, 'member reads existing cache');
ok(call($desktop, 'standing.list')->{ok}, 'second session reads cache');
ok(call($other, 'standing.list')->{ok}, 'other alliance cache');
ok(!call($guest, 'warranty.grant', vo_character_id => 9101, name => 'Visiting Pilot', duration_seconds => 60)->{ok}, 'guest denied');
ok(!call($alt, 'warranty.grant', vo_character_id => 9101, name => 'Visiting Pilot', duration_seconds => 60)->{ok}, 'unallied alternate denied');
ok(!call($member, 'warranty.grant', vo_character_id => 9101, name => 'Visiting Pilot', duration_seconds => 60)->{ok}, 'standing editing does not allow warranty editing');
ok(!call($member, 'warranty.revoke', vo_character_id => 9101)->{ok}, 'standing editor cannot cancel protection');
for my $duration (undef, 0, -1, '1.5', '24d', '01', 315360001, [], {}) {
    ok(!call($founder, 'warranty.grant', vo_character_id => 9101, name => 'Visiting Pilot', duration_seconds => $duration)->{ok},
        'invalid duration rejected');
}
ok(!call($founder, 'warranty.grant', vo_character_id => 9101, name => '', duration_seconds => 60)->{ok}, 'blank target denied');
ok(!call($founder, 'warranty.grant', name => 'Visiting Pilot', duration_seconds => 60)->{ok}, 'name-only warranty grant denied');

# Recreate test protection targets using confirmed permanent VO IDs.
ok(call($founder, 'standing.set', vo_character_id => 9101, name => 'Visiting Pilot',
    standing => 'kos', note => 'Existing note')->{ok}, 'new ID-based standing');
event($_, 'standing.changed') for ($founder, $member, $desktop);
ok(call($other, 'standing.set', vo_character_id => 9101, name => 'Visiting Pilot', standing => 'ally')->{ok},
    'other alliance has independent ID-based standing');
event($other, 'standing.changed');
my $time_before = time;
my $granted = call($founder, 'warranty.grant', vo_character_id => 9101, name => 'Visiting Pilot', duration_seconds => 86400,
    alliance_id => 2, player_id => 3, character_id => 3, warranty_expires_at => 1);
ok($granted->{ok}, 'administrator grants warranty');
is_deeply([@$granted{qw(alliance_id revision)}], [1, 10], 'trusted alliance with incremented revision');
my $event = event($founder, 'standing.changed');
my $expiry = $event->{record}{warranty_expires_at};
ok($expiry >= $time_before + 86400 && $expiry <= time + 86400, 'expiry based on server time');
is_deeply($event->{record}, { vo_character_id => 9101, name => 'Visiting Pilot', standing => 'kos', note => 'Existing note',
    warranty_expires_at => $expiry }, 'warranty preserves existing standing and note');
for my $p ($member, $desktop) {
    is_deeply(event($p, 'standing.changed'), $event, 'reader receives full protection update');
}
no_event($other, 'other alliance sees no warranty');
no_event($alt, 'unallied same-account alternate sees no warranty');
no_event($guest, 'guest sees no warranty');
is_deeply(call($member, 'standing.get', vo_character_id => 9101)->{record}, $event->{record},
    'same combined record available through target lookup');
is(call($other, 'standing.get', vo_character_id => 9101)->{record}{warranty_expires_at}, undef,
    'other alliance has own standing and no warranty');

ok(call($founder, 'warranty.grant', vo_character_id => 9101, name => 'Visiting Pilot', duration_seconds => 3600)->{ok}, 'renew active warranty');
$expiry += 3600;
for my $p ($founder, $member, $desktop) {
    my $e = event($p, 'standing.changed');
    is($e->{record}{warranty_expires_at}, $expiry, 'renewal adds to previous expiration');
}
ok(call($member, 'standing.set', vo_character_id => 9101, name => 'Visiting Pilot', standing => 'ally', note => 'New base')->{ok},
    'standing editor can edit base while protected');
for my $p ($founder, $member, $desktop) {
    my $e = event($p, 'standing.changed');
    is_deeply([@{$e->{record}}{qw(standing warranty_expires_at)}], ['ally', $expiry], 'base edit preserves warranty');
}
ok(call($member, 'standing.remove', vo_character_id => 9101)->{ok}, 'remove base standing');
for my $p ($founder, $member, $desktop) {
    my $e = event($p, 'standing.changed');
    is_deeply($e->{record}, { vo_character_id => 9101, name => 'Visiting Pilot', standing => undef, note => '', warranty_expires_at => $expiry },
        'removing base preserves warranty-only record');
}
ok(call($founder, 'standing.set', vo_character_id => 9101, name => 'Visiting Pilot', standing => 'kos')->{ok}, 'restore base');
event($_, 'standing.changed') for ($founder, $member, $desktop);
ok(call($founder, 'warranty.revoke', vo_character_id => 9101)->{ok}, 'administrator revokes warranty');
for my $p ($founder, $member, $desktop) {
    is_deeply(event($p, 'standing.changed')->{record}, { vo_character_id => 9101, name => 'Visiting Pilot', standing => 'kos', note => '' },
        'revocation preserves current base');
}

# A warranty-only character can expire without a scheduled write or a new event.
ok(call($founder, 'warranty.grant', vo_character_id => 9102, name => 'No Account Pilot', duration_seconds => 1)->{ok}, 'new warranty-only target');
my $short = event($founder, 'standing.changed');
my $short_expiry = $short->{record}{warranty_expires_at};
event($_, 'standing.changed') for ($member, $desktop);
is($short->{record}{standing}, undef, 'no default standing forced');
my $elapsed_limit = clock_gettime(CLOCK_MONOTONIC) + 3;
while (time < $short_expiry && clock_gettime(CLOCK_MONOTONIC) < $elapsed_limit) {
    $server->loop->run_for(0.05);
}
ok(time >= $short_expiry, 'short warranty has expired');
my $expired = call($member, 'standing.get', vo_character_id => 9102);
is($expired->{record}{vo_character_id}, 9102, 'record is keyed by permanent VO ID');
is($expired->{record}{warranty_expires_at}, $short_expiry, 'expired warranty remains known');
is($expired->{revision}, $short->{revision}, 'expiration does not write or advance revision');
no_event($member, 'no expiration push required');
$time_before = time;
ok(call($founder, 'warranty.grant', vo_character_id => 9102, name => 'No Account Pilot', duration_seconds => 90)->{ok}, 'renew expired protection');
my $renewed = event($founder, 'standing.changed');
my $renewed_expiry = $renewed->{record}{warranty_expires_at};
ok($renewed_expiry >= $time_before + 90 && $renewed_expiry <= time + 90, 'expired renewal starts now');
event($_, 'standing.changed') for ($member, $desktop);
ok(call($founder, 'warranty.revoke', vo_character_id => 9102)->{ok}, 'revoke only warranty');
for my $p ($founder, $member, $desktop) {
    is(event($p, 'standing.changed')->{record}, undef, 'no remaining status becomes a tombstone');
}

# Grant and revoke warrant editing independently, even while read permission is absent.
ok(call($founder, 'alliance.permission_grant', target_character_id => 2, permission => 'warranty_write')->{ok}, 'delegate warranty editing');
event($_, 'standing.invalidated') for ($member, $desktop);
ok(call($founder, 'alliance.permission_revoke', target_character_id => 2, permission => 'standing_read')->{ok}, 'revoke reading');
event($_, 'standing.invalidated') for ($member, $desktop);
ok(!call($member, 'standing.list')->{ok}, 'writer without read cannot view');
my $write_only = call($member, 'warranty.grant', vo_character_id => 9101, name => 'Visiting Pilot', duration_seconds => 3600);
ok($write_only->{ok}, 'write-only member may issue warranty');
ok(!exists($write_only->{record}) && !exists($write_only->{warranty_expires_at}), 'write result contains no private status');
my $final = event($founder, 'standing.changed');
no_event($member, 'write-only sender receives no private event');
no_event($desktop, 'read revocation enforced across sessions');
ok(call($founder, 'alliance.permission_revoke', target_character_id => 2, permission => 'warranty_write')->{ok}, 'revoke warranty editing');
event($_, 'standing.invalidated') for ($member, $desktop);
ok(!call($member, 'warranty.revoke', vo_character_id => 9101)->{ok}, 'revocation enforced immediately');
ok(call($other, 'warranty.grant', vo_character_id => 9101, name => 'Visiting Pilot', duration_seconds => 60)->{ok}, 'other alliance grants separate protection');
my $other_event = event($other, 'standing.changed');
is($other_event->{record}{standing}, 'ally', 'other alliance preserves own standing');
no_event($founder, 'other alliance event remains private');
no_event($member, 'revoked reader remains excluded');

# Standings, warranties, revision and revoked grants survive a clean server restart.
$server->stop;
$server = Skynet::Server->new(port => 0, database_path => $path);
$server->start;
$founder = login('Founder', 'Founder');
$member = login('Member', 'Member');
$other = login('Other', 'Other');
my $stored = call($founder, 'standing.get', vo_character_id => 9101);
is_deeply($stored->{record}, $final->{record}, 'combined record persisted');
is($stored->{revision}, $final->{revision}, 'combined revision persisted');
is_deeply(call($other, 'standing.get', vo_character_id => 9101)->{record}, $other_event->{record},
    'other alliance persisted independently');
ok(!call($member, 'standing.list')->{ok}, 'revoked reading stays revoked');
ok(!call($member, 'warranty.grant', vo_character_id => 9101, name => 'Visiting Pilot', duration_seconds => 60)->{ok}, 'revoked editing stays revoked');
$server->stop;
$db = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1, PrintError => 0 });
is($db->selectrow_array('PRAGMA user_version'), 23, 'v10 migrated to v23');
is_deeply($db->selectall_arrayref('PRAGMA foreign_key_check'), [], 'migration and edits preserve integrity');
$db->disconnect;
done_testing;
