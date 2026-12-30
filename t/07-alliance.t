use v5.36;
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
my $path = "$directory/test.sqlite3";
my $server;

# Reopen the same database on a kernel-selected port.
sub start_server () {
    $server = Skynet::Server->new(port => 0, database_path => $path);
    $server->start;
}

# Open a real TCP connection and keep its input buffer separate.
sub connect_peer () {
    my $socket = IO::Socket::INET->new(
        PeerAddr => '127.0.0.1', PeerPort => $server->port, Proto => 'tcp', Timeout => 3,
    ) or BAIL_OUT("Connect failed: $!");
    return { socket => $socket, select => IO::Select->new($socket), input => '' };
}

# Send an RPC and pump the loop until its response arrives.
sub call ($peer, $action, %fields) {
    my $bytes = frame_message({ action => $action, %fields });
    syswrite($peer->{socket}, $bytes) == length($bytes) or die 'Send failed';
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 4;
    while (!has_frame($peer->{input})) {
        die "No reply for $action\n" if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $server->loop->run_once(20);
        if ($peer->{select}->can_read(0)) {
            my $n = sysread($peer->{socket}, my $chunk, 4096);
            die 'Unexpected disconnect' unless $n;
            $peer->{input} .= $chunk;
        }
    }
    my $reply = take_message(\$peer->{input});
    is($reply->{action}, $action . '_result', "$action response");
    return $reply;
}

# Send a character-scoped alliance RPC.
sub alliance ($peer, $method, %fields) { call($peer, "alliance.$method", %fields) }

# Simulate a game login with the current game character.
sub login ($peer, $username, $name = undef) {
    return call($peer, 'account.login', username => $username, password => 'x',
        (defined($name) ? (character_name => $name) : ()));
}

# Register a disposable local account; automatic login must not select a character.
sub register ($peer, $username) {
    my $reply = call($peer, 'account.register', username => $username, password => 'x');
    ok($reply->{ok} && $reply->{player}, "$username registered and logged in");
    ok(!defined $reply->{character}, 'no character selected during registration');
}

# Start with a real version 2 schema and an existing account/character.
require DBI;
require Crypt::Argon2;
{
    my $dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1 });
    $dbh->do('CREATE TABLE development_counter (id INTEGER PRIMARY KEY, value INTEGER NOT NULL)');
    $dbh->do('INSERT INTO development_counter VALUES (1, 42)');
    $dbh->do(q{CREATE TABLE players (
        id INTEGER PRIMARY KEY, username TEXT NOT NULL COLLATE NOCASE UNIQUE,
        password_hash TEXT NOT NULL
    )});
    $dbh->do(q{CREATE TABLE characters (
        id INTEGER PRIMARY KEY, player_id INTEGER NOT NULL REFERENCES players(id),
        name TEXT NOT NULL COLLATE NOCASE, UNIQUE(player_id, name)
    )});
    my $hash = Crypt::Argon2::argon2id_pass('x', '0123456789abcdef', 2, '19M', 1, 32);
    $dbh->do('INSERT INTO players VALUES (7, ?, ?)', undef, 'Founder', $hash);
    $dbh->do('INSERT INTO characters VALUES (10, 7, ?)', undef, 'Founder Pilot!');
    $dbh->do('PRAGMA application_id = 0x534B594E');
    $dbh->do('PRAGMA user_version = 2');
    $dbh->disconnect;
}
start_server();
my $a = connect_peer();
ok(!alliance($a, 'status')->{ok}, 'login required');
my $alice = login($a, 'Founder', 'Founder Pilot!');
is($alice->{character}{id}, 10, 'existing v2 character preserved');
is($alice->{player}{id}, 7, 'existing account preserved');
my $aid = $alice->{character}{id};
ok(!alliance($a, 'create', name => ' ')->{ok}, 'blank alliance name rejected');
my $ito = alliance($a, 'create', name => 'ITO');
ok($ito->{ok}, 'alliance created');
is($ito->{alliance}{role}, 'administrator', 'founder becomes administrator');
is_deeply($ito->{alliance}{permissions}, ['asteroid_read', 'asteroid_write', 'invite', 'presence_read', 'sighting_receive', 'sighting_report', 'standing_read', 'standing_write', 'warranty_write'], 'administrator has all implemented permissions');
is_deeply($ito->{members}, [{ id => $aid, name => 'Founder Pilot!', role => 'administrator', permissions => ['asteroid_read', 'asteroid_write', 'invite', 'presence_read', 'sighting_receive', 'sighting_report', 'standing_read', 'standing_write', 'warranty_write'] }],
    'founder is the initial member');
ok(!alliance($a, 'create', name => 'Other')->{ok}, 'character cannot create a second alliance');
ok(!alliance($a, 'leave')->{ok}, 'administrator cannot orphan alliance');
ok(!alliance($a, 'remove', target_character_id => $aid)->{ok}, 'administrator cannot remove self');

my $alt = connect_peer();
my $alt_id = login($alt, 'Founder', 'Alternate Pilot')->{character}{id};
ok(!alliance($alt, 'status')->{alliance}, 'another character on same account remains unaffiliated');
ok(!alliance($alt, 'create', name => 'ito')->{ok}, 'same alliance name rejected case-insensitively');

my $b = connect_peer();
register($b, 'Member');
ok(!alliance($b, 'create', name => 'No Character')->{ok}, 'account must select a character');
ok(call($b, 'account.logout')->{ok}, 'log out before game login');
my $bid = login($b, 'Member', 'Member Pilot')->{character}{id};
ok($bid, 'game login provided a member character');

my $c = connect_peer();
register($c, 'Another');
ok(call($c, 'account.logout')->{ok}, 'log out before game login');
my $cid = login($c, 'Another', 'Other Pilot')->{character}{id};
my $other = alliance($c, 'create', name => 'Other');
ok($other->{ok}, 'another alliance created');

is_deeply(alliance($a, 'find_character', name => 'Member Pilot')->{characters},
    [{ id => $bid, name => 'Member Pilot' }], 'find character by name without exposing account data');
ok(!alliance($alt, 'invite', target_character_id => $bid, character_id => $aid)->{ok},
    'alternate character cannot borrow administrator permissions');
my $cross_invite = alliance($a, 'invite', target_character_id => $cid);
ok($cross_invite->{ok}, 'can invite a character in another alliance');
my $cross_id = $cross_invite->{invitation}{id};
is_deeply(alliance($c, 'invitations')->{invitations}, [{
    id => $cross_id, alliance_id => $ito->{alliance}{id}, alliance_name => 'ITO',
    invited_by => 'Founder Pilot!',
}], 'allied recipient sees cross-alliance invitation');
ok(!alliance($c, 'accept', invitation_id => $cross_id)->{ok}, 'allied recipient must leave before accepting');
ok(alliance($c, 'decline', invitation_id => $cross_id)->{ok}, 'allied administrator can decline');
is_deeply(alliance($c, 'invitations')->{invitations}, [], 'declined invitation removed');
is(alliance($c, 'status')->{alliance}{id}, $other->{alliance}{id}, 'decline does not change existing membership');
ok(!alliance($a, 'invite', target_character_id => $aid)->{ok}, 'cannot invite own alliance administrator');
my $invite = alliance($a, 'invite', target_character_id => $bid);
ok($invite->{ok}, 'administrator invites character');
my $iid = $invite->{invitation}{id};
ok(!alliance($a, 'invite', target_character_id => $bid)->{ok}, 'duplicate invitation rejected');
ok(!alliance($b, 'status')->{alliance}, 'invitation does not change membership');
is_deeply(alliance($b, 'invitations')->{invitations}, [{
    id => $iid, alliance_id => $ito->{alliance}{id}, alliance_name => 'ITO',
    invited_by => 'Founder Pilot!',
}], 'only recipient sees invitation');
is_deeply(alliance($alt, 'invitations')->{invitations}, [], 'other character sees no invitation');
ok(!alliance($alt, 'accept', invitation_id => $iid)->{ok}, 'other character cannot accept invitation');
ok(!alliance($alt, 'decline', invitation_id => $iid)->{ok}, 'other character cannot decline invitation');
ok(alliance($b, 'decline', invitation_id => $iid)->{ok}, 'recipient may decline');
ok(!alliance($b, 'accept', invitation_id => $iid)->{ok}, 'declined invitation cannot be accepted');
my $second = alliance($a, 'invite', target_character_id => $bid)->{invitation}{id};
isnt($second, $iid, 'new invitation has a new ID');
my $competing = alliance($c, 'invite', target_character_id => $bid)->{invitation}{id};
ok($competing, 'unaffiliated character can receive competing invitations');

my $joined = alliance($b, 'accept', invitation_id => $second);
is($joined->{alliance}{id}, $ito->{alliance}{id}, 'accepting joins invite alliance');
is($joined->{alliance}{role}, 'member', 'ordinary member, not administrator');
is_deeply($joined->{alliance}{permissions}, ['asteroid_read', 'asteroid_write', 'presence_read', 'sighting_receive', 'sighting_report', 'standing_read'], 'new member has default member permissions only');
is(scalar @{ $joined->{members} }, 2, 'both alliance members visible');
is_deeply(alliance($b, 'invitations')->{invitations}, [], 'joining clears outstanding invitations');
ok(!alliance($b, 'accept', invitation_id => $competing)->{ok}, 'cannot join competing alliance');
ok(!alliance($b, 'create', name => 'Third')->{ok}, 'member cannot create another alliance');
ok(!alliance($b, 'invite', target_character_id => $alt_id)->{ok}, 'invite delegation not granted yet');
ok(!alliance($b, 'remove', target_character_id => $aid)->{ok}, 'member cannot remove administrator');
ok(!alliance($c, 'remove', target_character_id => $bid)->{ok}, 'foreign administrator cannot remove unrelated member');

my $desktop = connect_peer();
ok(login($desktop, 'Member')->{ok}, 'desktop logs in');
ok(call($desktop, 'account.character_select', character_id => $bid)->{ok}, 'desktop shares game character');
is(alliance($desktop, 'status')->{alliance}{id}, $ito->{alliance}{id}, 'both connections see membership');
# Check the permission boundary through live connections, not just database calls.
my %grant = (target_character_id => $bid, permission => 'invite');
my $anonymous = connect_peer();
ok(!alliance($anonymous, 'permission_grant', %grant)->{ok}, 'anonymous grant denied');
ok(!alliance($b, 'permission_grant', %grant)->{ok}, 'member cannot grant own permission');
ok(!alliance($c, 'permission_grant', %grant)->{ok}, 'other alliance administrator cannot grant');
ok(!alliance($c, 'permission_revoke', %grant)->{ok}, 'other alliance administrator cannot revoke');
ok(!alliance($a, 'permission_grant', target_character_id => $aid, permission => 'invite')->{ok}, 'administrator grant is implicit');
ok(!alliance($a, 'permission_revoke', target_character_id => $aid, permission => 'invite')->{ok}, 'administrator cannot revoke implicit permission');
ok(!alliance($a, 'permission_grant', target_character_id => $alt_id, permission => 'invite')->{ok}, 'cannot grant to an unallied character');
ok(!alliance($a, 'permission_grant', target_character_id => $bid, permission => 'remove')->{ok}, 'unimplemented permission rejected');
ok(!alliance($a, 'permission_grant', target_character_id => $bid, permission => [ 'invite' ])->{ok}, 'invalid permission type rejected');
ok(!alliance($a, 'permission_grant', permission => 'invite')->{ok}, 'target required');
ok(!alliance($a, 'permission_grant', target_character_id => $bid)->{ok}, 'permission name required');

my $granted = alliance($a, 'permission_grant', %grant);
ok($granted->{ok}, 'administrator grants invite permission');
is_deeply((grep { $_->{id} == $bid } @{ $granted->{members} })[0]{permissions}, ['asteroid_read', 'asteroid_write', 'invite', 'presence_read', 'sighting_receive', 'sighting_report', 'standing_read'],
    'grant result includes updated member permissions');
ok(alliance($a, 'permission_grant', %grant)->{ok}, 'repeated grant is idempotent');
is_deeply(alliance($b, 'status')->{alliance}{permissions}, ['asteroid_read', 'asteroid_write', 'invite', 'presence_read', 'sighting_receive', 'sighting_report', 'standing_read'], 'game connection reads current grant');
is_deeply(alliance($desktop, 'status')->{alliance}{permissions}, ['asteroid_read', 'asteroid_write', 'invite', 'presence_read', 'sighting_receive', 'sighting_report', 'standing_read'], 'desktop sees same grant');
ok(!alliance($b, 'permission_grant', target_character_id => $aid, permission => 'invite')->{ok}, 'delegated member cannot grant');
ok(!alliance($b, 'permission_revoke', %grant)->{ok}, 'delegated member cannot revoke');
ok(!alliance($b, 'remove', target_character_id => $aid)->{ok}, 'invite permission does not grant removal');
my $b_alt = connect_peer();
my $b_alt_login = login($b_alt, 'Member', 'Member Alternate');
ok($b_alt_login->{ok}, 'second character on member account');
my $b_alt_id = $b_alt_login->{character}{id};
ok(!alliance($b_alt, 'invite', target_character_id => $alt_id, character_id => $bid)->{ok},
    'other character cannot borrow delegated permission');
my $delegated = alliance($desktop, 'invite', target_character_id => $alt_id);
ok($delegated->{ok}, 'delegated member sends invitation');
is(alliance($alt, 'invitations')->{invitations}[0]{invited_by}, 'Member Pilot', 'invitation records actual inviting character');

my $revoked = alliance($a, 'permission_revoke', %grant);
ok($revoked->{ok}, 'administrator revokes invite permission');
is_deeply((grep { $_->{id} == $bid } @{ $revoked->{members} })[0]{permissions}, ['asteroid_read', 'asteroid_write', 'presence_read', 'sighting_receive', 'sighting_report', 'standing_read'], 'revoke returns changed roster');
ok(!alliance($b, 'invite', target_character_id => $b_alt_id)->{ok}, 'revocation takes effect without reconnecting');
# Existing invitations were authorized when issued, so revocation affects only future invitations.
is(alliance($alt, 'invitations')->{invitations}[0]{id}, $delegated->{invitation}{id}, 'issued invitation remains valid');
ok(alliance($alt, 'accept', invitation_id => $delegated->{invitation}{id})->{ok}, 'recipient can accept existing invite');
ok(alliance($alt, 'leave')->{ok}, 'delegated invite recipient can leave');
ok(!alliance($desktop, 'invite', target_character_id => $alt_id)->{ok}, 'revoked desktop cannot send a new invitation');
ok(alliance($a, 'permission_revoke', %grant)->{ok}, 'repeated revoke is idempotent');

ok(alliance($a, 'permission_grant', %grant)->{ok}, 'restore grant before removal');
ok(alliance($a, 'remove', target_character_id => $bid)->{ok}, 'administrator removes member');
ok(!alliance($b, 'status')->{alliance}, 'game session sees removal');
ok(!alliance($desktop, 'status')->{alliance}, 'desktop sees same removal without reconnecting');

my $rejoin = alliance($a, 'invite', target_character_id => $bid)->{invitation}{id};
ok(alliance($b, 'accept', invitation_id => $rejoin)->{ok}, 'removed member may rejoin');
is_deeply(alliance($b, 'status')->{alliance}{permissions}, ['asteroid_read', 'asteroid_write', 'presence_read', 'sighting_receive', 'sighting_report', 'standing_read'], 'rejoining does not restore removed grants');
ok(!alliance($a, 'invite', target_character_id => $bid)->{ok}, 'cannot invite a current member of same alliance');
my $invited_again = alliance($c, 'invite', target_character_id => $bid)->{invitation}{id};
ok($invited_again, 'other alliance can invite current member');
ok(!alliance($b, 'accept', invitation_id => $invited_again)->{ok}, 'cannot accept while allied');
is(alliance($b, 'invitations')->{invitations}[0]{id}, $invited_again, 'failed acceptance preserves invite');
ok(alliance($b, 'leave')->{ok}, 'member leaves again');
is(alliance($b, 'invitations')->{invitations}[0]{id}, $invited_again, 'invite survives leaving');
ok(alliance($desktop, 'accept', invitation_id => $invited_again)->{ok},
    'desktop can accept without affecting game character selection');
is(alliance($b, 'status')->{alliance}{id}, $other->{alliance}{id}, 'game session sees new alliance');
is_deeply(alliance($b, 'status')->{alliance}{permissions}, ['asteroid_read', 'asteroid_write', 'presence_read', 'sighting_receive', 'sighting_report', 'standing_read'], 'grant did not carry into another alliance');
ok(alliance($c, 'permission_grant', %grant)->{ok}, 'new alliance administrator grants permission');
ok(alliance($b, 'leave')->{ok}, 'ordinary member can leave');
ok(!alliance($desktop, 'status')->{alliance}, 'desktop sees departure');
my $return_other = alliance($c, 'invite', target_character_id => $bid)->{invitation}{id};
ok(alliance($b, 'accept', invitation_id => $return_other)->{ok}, 'member rejoins second alliance');
is_deeply(alliance($b, 'status')->{alliance}{permissions}, ['asteroid_read', 'asteroid_write', 'presence_read', 'sighting_receive', 'sighting_report', 'standing_read'], 'leaving clears grants in the same alliance');
ok(alliance($b, 'leave')->{ok}, 'leave second alliance');
my $persist = alliance($a, 'invite', target_character_id => $bid)->{invitation}{id};
ok($persist, 'pending invitation created before restart');
$server->stop;

# Verify migration and persistence without changing the application database.
my $dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1 });
is($dbh->selectrow_array('PRAGMA user_version'), 16, 'version 2 migrated to version 16');
is($dbh->selectrow_array('SELECT value FROM development_counter'), 42, 'old counter unchanged');
is($dbh->selectrow_array('SELECT COUNT(*) FROM alliance_permissions'), 0, 'departed and removed grants deleted from database');
$dbh->disconnect;
start_server();
my $again = connect_peer();
ok(login($again, 'Founder', 'Founder Pilot!')->{ok}, 'administrator can log back in');
is(alliance($again, 'status')->{alliance}{id}, $ito->{alliance}{id}, 'alliance persists');
my $recipient = connect_peer();
ok(login($recipient, 'Member', 'Member Pilot')->{ok}, 'member can log back in');
is(alliance($recipient, 'invitations')->{invitations}[0]{id}, $persist, 'invitation persists across restart');
ok(alliance($recipient, 'accept', invitation_id => $persist)->{ok}, 'persisted invitation can be accepted');
is(scalar @{ alliance($again, 'status')->{members} }, 2, 'member list updated after restart');
ok(alliance($again, 'permission_grant', %grant)->{ok}, 'grant saved before restart');
$server->stop;
start_server();
my $persisted_member = connect_peer();
ok(login($persisted_member, 'Member', 'Member Pilot')->{ok}, 'member logs in after restart');
is_deeply(alliance($persisted_member, 'status')->{alliance}{permissions}, ['asteroid_read', 'asteroid_write', 'invite', 'presence_read', 'sighting_receive', 'sighting_report', 'standing_read'], 'delegated permission survives server restart');
ok(alliance($persisted_member, 'invite', target_character_id => $alt_id)->{ok}, 'persisted grant authorizes new invitation');
$server->stop;
done_testing;
