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
my $path = "$dir/standings.sqlite3";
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
# Model a version 9 database. Existing grants must survive the migration.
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
$db->do('PRAGMA user_version=9');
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
        ok(defined(delete $message->{server_time}), 'server time included');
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
my $other = login('Other', 'Other');
my $alt = login('Member', 'Alt');
my $desktop = login('Member', undef, 2);
my $guest = peer();

ok(!call($guest, 'standing.list')->{ok}, 'login required');
ok(!call($alt, 'standing.list')->{ok}, 'alliance required');
my $empty = call($member, 'standing.list', alliance_id => 2);
is_deeply([@$empty{qw(ok alliance_id revision records next_after)}], [1, 1, 0, [], undef],
    'new cache is empty with trusted alliance and revision');
ok(call($desktop, 'standing.list')->{ok}, 'desktop can read');
is_deeply(call($member, 'alliance.status')->{alliance}{permissions},
    [qw(asteroid_read asteroid_write standing_read)], 'migration grants read only and preserves prior grants');
ok(!call($member, 'standing.set', vo_character_id => 9001, name => 'No Account Pilot', standing => 'ally')->{ok},
    'member cannot write by default');
for my $fields (
    { name => 'Pilot', standing => 'kos' },
    (map { +{ vo_character_id => $_, name => 'Pilot', standing => 'kos' } }
        (undef, 0, -1, '1.5', '001', '1000000000000000', [], {})),
    { vo_character_id => 9001, name => '', standing => 'kos' }, { vo_character_id => 9001, name => [], standing => 'ally' },
    { vo_character_id => 9001, name => "Bad\nName", standing => 'neutral' }, { vo_character_id => 9001, name => 'X' x 257, standing => 'ally' },
    { vo_character_id => 9001, name => 'Pilot', standing => 'hostile' }, { vo_character_id => 9001, name => 'Pilot', standing => 'kos', note => [] },
    { vo_character_id => 9001, name => 'Pilot', standing => 'kos', note => 'x' x 513 },
) {
    ok(!call($founder, 'standing.set', %$fields)->{ok}, 'invalid standing rejected');
}
ok(!call($founder, 'standing.list', after => 1)->{ok}, 'continuation requires revision');
ok(!call($founder, 'standing.list', after => 'Pilot', revision => 0)->{ok}, 'name-based continuation rejected');
my $set = call($founder, 'standing.set', vo_character_id => 9001, name => 'No Account Pilot', standing => 'kos',
    note => 'Test <&> {{note}}', alliance_id => 2, character_id => 3);
is_deeply([@$set{qw(ok alliance_id revision)}], [1, 1, 1], 'first revision committed in own alliance');
my $expected = { action => 'standing.changed', alliance_id => 1, revision => 1, vo_character_id => 9001,
    record => { vo_character_id => 9001, name => 'No Account Pilot', standing => 'kos', note => 'Test <&> {{note}}' } };
is_deeply(event($founder, 'standing.changed'), $expected, 'writer gets update');
is_deeply(event($member, 'standing.changed'), $expected, 'game member gets update');
is_deeply(event($desktop, 'standing.changed'), $expected, 'desktop member gets same update');
no_event($other, 'other alliance receives no update');
no_event($alt, 'same account unallied alternate gets no update');
no_event($guest, 'guest receives no update');
is_deeply(call($member, 'standing.get', vo_character_id => 9001)->{record}, $expected->{record},
    'ID lookup for an unregistered character');
is(call($member, 'standing.get', vo_character_id => 9002)->{record}, undef, 'unlisted VO ID is unknown');
is(call($other, 'standing.get', vo_character_id => 9001)->{record}, undef, 'other alliance has no record');
ok(call($other, 'standing.set', vo_character_id => 9001, name => 'No Account Pilot', standing => 'ally')->{ok},
    'other alliance links independent standing');
is(event($other, 'standing.changed')->{record}{standing}, 'ally', 'other alliance receives its own change');
no_event($member, 'first alliance not notified about other alliance');
is(call($member, 'standing.get', vo_character_id => 9001)->{record}{standing}, 'kos', 'first alliance unaffected');

ok(call($founder, 'alliance.permission_grant', target_character_id => 2, permission => 'standing_write')->{ok},
    'administrator delegates editing');
event($member, 'standing.invalidated');
event($desktop, 'standing.invalidated');
ok(call($member, 'standing.set', vo_character_id => 9001, name => 'Renamed Pilot', standing => 'neutral')->{ok}, 'delegated update');
for my $p ($founder, $member, $desktop) {
    my $e = event($p, 'standing.changed');
    is($e->{record}{standing}, 'neutral', 'neutral is explicit');
    is($e->{record}{name}, 'Renamed Pilot', 'display name updated');
    is($e->{revision}, 2, 'update increments revision');
}
is(scalar @{ call($member, 'standing.list')->{records} }, 1, 'display name changes do not duplicate record');

ok(call($founder, 'alliance.permission_revoke', target_character_id => 2, permission => 'standing_read')->{ok},
    'revoke read while write remains');
event($member, 'standing.invalidated');
event($desktop, 'standing.invalidated');
ok(!call($member, 'standing.get', vo_character_id => 9001)->{ok}, 'revoked lookup denied immediately');
ok(!call($desktop, 'standing.list')->{ok}, 'revoked list denied on second connection');
ok(call($member, 'standing.remove', vo_character_id => 9001)->{ok}, 'write-only can remove');
my $removed = event($founder, 'standing.changed');
is_deeply([@$removed{qw(vo_character_id record revision)}], [9001, undef, 3], 'remove is a revisioned tombstone');
no_event($member, 'write-only receives no private event');
no_event($desktop, 'revocation applies to all sessions');
is(call($founder, 'standing.get', vo_character_id => 9001)->{record}, undef, 'removed is unknown');
is(call($other, 'standing.get', vo_character_id => 9002)->{record}, undef,
    'different VO ID never inherits standing');
ok(!call($founder, 'standing.get', name => 'No Account Pilot')->{ok}, 'name-only lookup rejected');

ok(call($founder, 'alliance.permission_revoke', target_character_id => 2, permission => 'standing_write')->{ok},
    'revoke editing');
event($member, 'standing.invalidated');
event($desktop, 'standing.invalidated');
ok(!call($member, 'standing.remove', vo_character_id => 9001)->{ok}, 'write revocation enforced');
# Fill more than one page, with notes close to the frame limit.
for my $i (1..18) {
    my $name = sprintf('Pilot %02d', $i);
    ok(call($founder, 'standing.set', vo_character_id => $i, name => $name, standing => 'ally', note => 'x' x 512)->{ok}, "set $name");
    event($founder, 'standing.changed');
}
my $page = call($founder, 'standing.list');
is(scalar @{$page->{records}}, 16, 'page is bounded');
is($page->{next_after}, 16, 'next cursor is last VO ID');
my $next = call($founder, 'standing.list', after => $page->{next_after}, revision => $page->{revision});
is_deeply([map { $_->{name} } @{$next->{records}}], ['Pilot 17', 'Pilot 18'], 'second page has remaining rows');
is($next->{next_after}, undef, 'last page has no continuation');
ok(call($founder, 'standing.set', vo_character_id => 17, name => 'Pilot 17', standing => 'kos')->{ok}, 'change while paging');
event($founder, 'standing.changed');
ok(!call($founder, 'standing.list', after => $page->{next_after}, revision => $page->{revision})->{ok},
    'old snapshot continuation rejected');
no_event($member, 'revoked member receives no subsequent standing changes');
no_event($other, 'other alliance still isolated');
ok(call($founder, 'alliance.permission_grant', target_character_id => 2, permission => 'standing_read')->{ok},
    'restore reading');
event($member, 'standing.invalidated');
event($desktop, 'standing.invalidated');
ok(call($member, 'standing.list')->{ok}, 'current cache available after grant');
ok(call($founder, 'alliance.remove', target_character_id => 2)->{ok}, 'remove member');
event($member, 'standing.invalidated');
event($desktop, 'standing.invalidated');
ok(!call($member, 'standing.list')->{ok}, 'removed member cannot list');
ok(call($founder, 'standing.set', vo_character_id => 18, name => 'Pilot 18', standing => 'neutral')->{ok}, 'write after member removal');
event($founder, 'standing.changed');
no_event($desktop, 'removed member receives no change');

# Restart and check the stored data and revision, preserving unrelated alliance records.
my $revision = call($founder, 'standing.list')->{revision};
$server->stop;
$server = Skynet::Server->new(port => 0, database_path => $path);
$server->start;
$founder = login('Founder', 'Founder');
$other = login('Other', 'Other');
is(call($founder, 'standing.get', vo_character_id => 17)->{record}{standing}, 'kos', 'standing persisted');
is(call($founder, 'standing.list')->{revision}, $revision, 'revision persisted');
is(call($other, 'standing.get', vo_character_id => 9001)->{record}{standing}, 'ally', 'independent standing persisted');
$server->stop;
$db = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1, PrintError => 0 });
is($db->selectrow_array('PRAGMA user_version'), 23, 'v9 migrated to v23');
is_deeply($db->selectall_arrayref('PRAGMA foreign_key_check'), [], 'migration and edits preserve integrity');
$db->disconnect;
done_testing;
