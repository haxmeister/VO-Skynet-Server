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
my $path = "$dir/intelligence.sqlite3";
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
# Model a version 8 database. Desk Only has an earlier revoked asteroid grant.
$db->do(q{INSERT INTO alliance_permissions VALUES (1,2,'asteroid_read'),(1,2,'asteroid_write'),(1,5,'asteroid_read')});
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
$db->do('PRAGMA user_version=8');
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

# Wait for the requested result, retaining any preceding sighting events.
sub call ($peer, $action, %params) {
    send_rpc($peer, $action, %params);
    my $reply;
    while (($reply = receive($peer))->{action} eq 'sighting.reported') {
        push @{ $peer->{events} }, $reply;
    }
    is($reply->{action}, $action . '_result', "$action result");
    return $reply;
}

# Log in as a game character, or select a desktop character by Skynet ID.
sub login ($user, $name = undef, $id = undef) {
    my $p = peer();
    my %game = defined($name) ? (character_name => $name) : ();
    my $reply = call($p, 'account.login', username => $user, password => 'x', %game);
    ok($reply->{ok}, "$user logged in");
    is($reply->{sighting_live}, 1, 'game login advertises sighting access') if defined $name;
    is($reply->{sighting_batch}, 1, 'game login advertises batch reports') if defined $name;
    ok(call($p, 'account.character_select', character_id => $id)->{ok}, 'desktop character selected') if defined $id;
    return $p;
}

# Read an authorized presence snapshot keyed by character ID.
sub online ($peer) {
    my $reply = call($peer, 'presence.list', alliance_id => 2, character_id => 3);
    ok($reply->{ok}, 'presence list allowed');
    is($reply->{alliance_id}, 1, 'trusted alliance selected');
    return { map { $_->{id} => $_ } @{ $reply->{characters} } };
}

# Verify the next live event, whether received before a result or separately.
sub got_sighting ($peer, $expected, $label) {
    my $event = shift(@{ $peer->{events} }) // receive($peer);
    ok(defined($event->{reported_at}) && $event->{reported_at} > 0, 'server timestamp present');
    delete $event->{reported_at};
    is_deeply($event, $expected, $label);
}

# Check that an excluded peer received no message.
sub no_sighting ($peer, $label) {
    $server->loop->run_for(0.025);
    read_peer($peer);
    is_deeply([$peer->{input}, @{ $peer->{events} }], [''], $label);
}

my $founder = login('Founder', 'Founder');
my $member = login('Member', 'Member');
my $other = login('Other', 'Other');
my $alt = login('Member', 'Alt');
my $desk = login('Member', undef, 5);
my $guest = peer();
my $second = login('Member', 'Member');

is_deeply(call($desk, 'alliance.status')->{alliance}{permissions},
    ['asteroid_read', 'presence_read', 'sighting_receive', 'sighting_report', 'standing_read'],
    'migration adds only the new grants, without restoring revoked asteroid write');
is_deeply([sort keys %{online($desk)}], [1,2], 'only own alliance game characters online, duplicate sessions collapsed');
is(online($desk)->{2}{sector}, undef, 'unreported sector is unknown');
ok(!call($guest, 'presence.list', alliance_id => 1, character_id => 1)->{ok}, 'guest cannot read presence');
ok(!call($alt, 'presence.list')->{ok}, 'unaffiliated alternate cannot borrow alliance presence');
ok(!call($desk, 'presence.update', sector => 5597, game_session => 1)->{ok}, 'desktop cannot pretend to be in game');
ok(!call($guest, 'presence.update', sector => 5597)->{ok}, 'guest cannot post location');
for my $sector (0, -5, 'Odia M-14', 2147483648, []) {
    ok(!call($member, 'presence.update', sector => $sector)->{ok}, 'invalid sector rejected');
}
ok(!call($member, 'presence.update')->{ok}, 'missing sector rejected');
ok(call($member, 'presence.update', sector => 5597, character_id => 3)->{ok}, 'game reports own location');
ok(call($founder, 'presence.update', sector => 5)->{ok}, 'founder reports location');
ok(call($other, 'presence.update', sector => 33)->{ok}, 'other alliance location');
ok(call($alt, 'presence.update', sector => 7)->{ok}, 'unallied game can report own location');
my $row = online($desk)->{2};
is_deeply([@$row{qw(sector sector_name system_id system_name)}], [5597,'Odia M-14',22,'Odia'],
    'presence displays game map location');
ok($row->{updated_at} > 0, 'location timestamp');
ok(call($second, 'presence.update', sector => 6)->{ok}, 'second same-character game reports newer sector');
is(online($desk)->{2}{sector}, 6, 'latest reporting session wins');
ok(call($second, 'presence.update', sector => undef)->{ok}, 'game clears location while unknown');
is(online($desk)->{2}{sector}, undef, 'newer explicitly unknown location wins');
close $second->{socket};
$server->loop->run_for(0.05);
is(online($desk)->{2}{sector}, 5597, 'disconnect falls back to other active game session');

ok(!call($member, 'sighting.report', name => 'Visitor', sector => 5)->{ok}, 'sighting must match reporting session location');
ok(!call($desk, 'sighting.report', name => 'Visitor', sector => 5597)->{ok}, 'desktop cannot report sightings');
ok(!call($alt, 'sighting.report', name => 'Visitor', sector => 7)->{ok}, 'unaffiliated character cannot report alliance sighting');
ok(!call($member, 'sighting.report', name => '', sector => 5597)->{ok}, 'blank observed name rejected');
ok(call($member, 'sighting.report', name => 'Visitor', sector => 5597, observer => { id => 3 }, alliance_id => 2)->{ok},
    'valid report broadcasts with server-side identity');
my $event = { action => 'sighting.reported', name => 'Visitor', sector => 5597, sector_name => 'Odia M-14',
    alliance_id => 1, observer => { id => 2, name => 'Member' } };
got_sighting($member, $event, 'sender receives if permitted');
got_sighting($founder, $event, 'administrator receives');
got_sighting($desk, $event, 'authorized desktop receives');
no_sighting($other, 'other alliance receives nothing');
no_sighting($alt, 'unallied alternate receives nothing');
no_sighting($guest, 'guest receives nothing');

my $batch_players = [{ name => 'Batch One', vo_character_id => 1234, faction_id => 1, guild_tag => 'TAG' },
    { name => 'Batch Two', vo_character_id => 5678 }];
ok(!call($member, 'sighting.report_batch', sector => 5597,
    players => [$batch_players->[0], { name => 'Invalid' }])->{ok}, 'invalid batch rejected as a whole');
no_sighting($founder, 'bad batch never partially broadcast');
ok(!call($desk, 'sighting.report_batch', sector => 5597, players => $batch_players)->{ok},
    'desktop cannot report a batch');
ok(call($member, 'presence.update', sector => 5597, sector_faction_id => 3)->{ok},
    'report sector alignment');
ok(call($member, 'sighting.report_batch', sector => 5597, players => $batch_players)->{ok},
    'valid batch accepted');
for my $peer ($member, $founder, $desk) {
    got_sighting($peer, { %$event, %{ $batch_players->[0] }, sector_faction_id => 3 },
        'first batched sighting includes observed appearance and sector faction');
    got_sighting($peer, { %$event, %{ $batch_players->[1] }, sector_faction_id => 3 },
        'second batched sighting uses legacy event format');
}
no_sighting($other, 'batch remains inside alliance');
ok(call($member, 'presence.update', sector => 5597)->{ok}, 'clear optional sector metadata');

ok(call($founder, 'alliance.permission_revoke', target_character_id => 2, permission => 'sighting_receive')->{ok},
    'receive permission revoked');
ok(call($member, 'sighting.report', name => 'Second', sector => 5597)->{ok}, 'receive revocation does not block reporting');
$event->{name} = 'Second';
got_sighting($founder, $event, 'administrator still receives');
got_sighting($desk, $event, 'desktop still receives');
no_sighting($member, 'revoked sender receives no echo');
ok(call($founder, 'alliance.permission_revoke', target_character_id => 2, permission => 'sighting_report')->{ok},
    'report permission revoked');
ok(!call($member, 'sighting.report', name => 'Denied', sector => 5597)->{ok}, 'revoked reporter refused');
ok(!call($member, 'sighting.report_batch', sector => 5597, players => $batch_players)->{ok}, 'revoked reporter cannot batch');
no_sighting($founder, 'denied report never broadcast');
ok(call($founder, 'alliance.permission_revoke', target_character_id => 2, permission => 'presence_read')->{ok},
    'presence reading revoked');
ok(!call($member, 'presence.list')->{ok}, 'revoked viewer cannot list');
ok(call($member, 'presence.update', sector => 5598)->{ok}, 'viewer permission does not prevent own location update');
is(online($desk)->{2}{sector}, 5598, 'authorized member sees update');

ok(call($member, 'account.logout')->{ok}, 'game login ends');
is_deeply([sort keys %{online($desk)}], [1], 'logout removes game presence');
$member = login('Member', 'Member');
is(online($desk)->{2}{sector}, undef, 'new game login has no stale sector');
ok(call($founder, 'alliance.remove', target_character_id => 5)->{ok}, 'desktop member removed');
ok(!call($desk, 'presence.list')->{ok}, 'removed member cannot read presence');
ok(call($founder, 'sighting.report', name => 'Final', sector => 5)->{ok}, 'administrator reports');
got_sighting($founder, { action => 'sighting.reported', name => 'Final', sector => 5,
    sector_name => 'Sol II E-1', alliance_id => 1, observer => { id => 1, name => 'Founder' } }, 'administrator receives own sighting');
no_sighting($desk, 'removed member receives no sighting');
no_sighting($member, 'revoked member still receives no sighting');
is($server->broadcast({ action => 'test' }, character_ids => []), 0, 'empty allowed recipient list is safe');
ok(!eval { $server->broadcast({ action => 'test' }, character_ids => [undef]); 1 }, 'invalid recipient list rejected');

$server->stop;
$server = Skynet::Server->new(port => 0, database_path => $path);
$server->start;
$founder = login('Founder', 'Founder');
$member = login('Member', 'Member');
is_deeply(call($member, 'alliance.status')->{alliance}{permissions},
    ['asteroid_read', 'asteroid_write', 'standing_read'], 'revoked intelligence grants remain revoked after restart');
is(online($founder)->{1}{sector}, undef, 'presence locations are not persisted');
ok(!call($member, 'presence.list')->{ok}, 'revoked presence permission survives restart');
# New game clients can watch the two grants independently of presence.
sub access ($peer, $alliance, $report, $receive) {
    is_deeply(call($peer, 'sighting.access', alliance_id => 2),
        {action => 'sighting.access_result', ok => 1, alliance_id => $alliance,
            can_report => $report, can_receive => $receive}, 'current trusted sighting access');
}
sub sighting_invalidated ($peer, $retry) {
    is_deeply(receive($peer), {action => 'sighting.invalidated', retry => $retry}, 'sighting access invalidated');
}
access($member, 1, 0, 0);
access($founder, 1, 1, 1);
ok(!call(peer(), 'sighting.access')->{ok}, 'guest cannot watch sighting access');
ok(call($founder, 'alliance.permission_grant', target_character_id => 2, permission => 'sighting_receive')->{ok},
    'receive granted to previously denied watch');
sighting_invalidated($member, 0);
sighting_invalidated($member, 1);
access($member, 1, 0, 1);
ok(call($founder, 'presence.update', sector => 5)->{ok}, 'reporter location');
ok(!call($founder, 'sighting.report', name => 'Visitor', sector => 5, vo_character_id => 0)->{ok},
    'invalid observed ID rejected');
ok(call($founder, 'sighting.report', name => 'Visitor', sector => 5, vo_character_id => 9876)->{ok},
    'report may include observed VO ID');
my $with_id = { action => 'sighting.reported', name => 'Visitor', sector => 5, sector_name => 'Sol II E-1',
    alliance_id => 1, observer => { id => 1, name => 'Founder' }, vo_character_id => 9876 };
got_sighting($member, $with_id, 'receive grant works without presence or reporting');
got_sighting($founder, $with_id, 'observed ID shared with permitted reporter');
ok(call($founder, 'alliance.permission_revoke', target_character_id => 2, permission => 'sighting_receive')->{ok},
    'receive revoked for watch');
sighting_invalidated($member, 0);
sighting_invalidated($member, 1);
access($member, 1, 0, 0);
ok(call($founder, 'alliance.permission_grant', target_character_id => 2, permission => 'sighting_report')->{ok},
    'only reporting granted');
sighting_invalidated($member, 0);
sighting_invalidated($member, 1);
access($member, 1, 1, 0);
ok(call($founder, 'alliance.remove', target_character_id => 2)->{ok}, 'watched member removed');
sighting_invalidated($member, 0);
sighting_invalidated($member, 1);
access($member, undef, 0, 0);

$server->stop;
$db = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1, PrintError => 0 });
is($db->selectrow_array('PRAGMA user_version'), 23, 'version 8 migrated to 23');
$db->disconnect;
done_testing;
