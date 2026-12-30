use v5.36;
use Test::More;
use DBI;
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib";
use Skynet::TestWire qw(frame_message has_frame take_message);
use IO::Socket::INET;
use IO::Select;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use Skynet::Server;

my $dir = tempdir(CLEANUP => 1);
my $path = "$dir/web.sqlite3";
my $server = Skynet::Server->new(port => 0, database_path => $path);
$server->start;
my $web = $server->web_accounts;

# Drive the real worker until a callback or socket response is available.
sub wait_until ($condition) {
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 5;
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
my $web_pass = 'WebTest123';
my $game_pass = 'GameTst123';
my $next_pass = 'NextTst123';

sub signup (%overrides) {
    return web_call('register', {
        web_username => 'WebOwner', web_password => $web_pass,
        game_username => 'GamePilot', game_password => $game_pass, %overrides,
    });
}
ok(!signup(web_password => 'x' x 9)->{ok}, 'short website password rejected');
ok(!signup(game_password => 'x' x 9)->{ok}, 'short game password rejected');
ok(!signup(game_password => $web_pass)->{ok}, 'same passwords rejected');
ok(!signup(web_password => 'x' x 257)->{ok}, 'oversized password rejected');
my $registered = signup();
ok($registered->{ok}, 'website signup accepts both 10-character passwords');
my $id = $registered->{result}{player_id};
ok($id, 'new permanent player ID returned');
ok(!exists $registered->{session_token}, 'signup requires a separate login');
ok(!signup(web_username => 'AnotherWeb')->{ok}, 'duplicate game username rejected');
ok(!signup(game_username => 'AnotherGame', web_username => 'WEBOWNER')->{ok},
    'duplicate website username rejected');

ok(!web_call('login', { username => 'GamePilot', password => $game_pass })->{ok},
    'game credentials do not log into the website');
ok(!web_call('login', { username => 'WebOwner', password => $game_pass })->{ok},
    'game password does not authorize website owner');
my $logged_in = web_call('login', { username => 'webowner', password => $web_pass });
ok($logged_in->{ok}, 'website credentials accepted');
is($logged_in->{result}{player_id}, $id, 'website owner has correct player ID');
my $token = $logged_in->{session_token};
is_deeply(web_call('details', $token), {
    ok => 1, result => { player_id => $id, game_username => 'GamePilot', web_username => 'WebOwner', email => undef, pending_email => undef, is_admin => 0 },
}, 'website details show both usernames and no sensitive data');
ok(!web_call('details', undef)->{ok}, 'no session cannot read details');

my $other = signup(web_username => 'OtherWeb', game_username => 'OtherGame',
    web_password => 'other website passphrase', game_password => 'other game passphrase');
ok($other->{ok}, 'another account created');

# The game port cannot dispatch private account actions.
my $socket = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $server->port,
    Proto => 'tcp', Timeout => 3) or BAIL_OUT("Connect failed: $!");
my $select = IO::Select->new($socket);
my $input = '';
sub send_messages (@messages) {
    my $bytes = join '', map { frame_message($_) } @messages;
    my $written = syswrite($socket, $bytes);
    die "Cannot send test messages" unless defined($written) && $written == length($bytes);
}
sub receive () {
    wait_until(sub {
        if ($select->can_read(0)) {
            my $n = sysread($socket, my $bytes, 4096);
            BAIL_OUT('Unexpected game disconnect') unless $n;
            $input .= $bytes;
        }
        return has_frame($input);
    }) or BAIL_OUT('No game reply');
    return take_message(\$input);
}

send_messages(
    { action => 'account.login_web', username => 'WebOwner', password => $web_pass },
    { action => 'private.account.login_web', username => 'WebOwner', password => $web_pass },
    { action => 'private.account.web_details', player_id => $id },
    { action => 'private.admin.accounts', player_id => $id },
    { action => 'private.admin.link_character', character_id => 1, vo_character_id => 12345 },
    { action => 'private.admin.retire_character', character_id => 1 },
    { action => 'private.admin.restore_character', character_id => 1 },
    { action => 'private.admin.character_access', character_id => 1 },
    { action => 'admin.link_character', character_id => 1, vo_character_id => 12345 },
    { action => 'admin.accounts' },
    { action => 'private.account.web_characters', player_id => $id },
    { action => 'private.account.register_managed', web_username => 'Fake' },
    { action => 'private.account.request_password_reset', username => 'WebOwner' },
    { action => 'private.account.reset_password', token => 'fake' },
    { action => 'system.ping' },
);
is_deeply(receive(), { action => 'system.pong' }, 'website operations are not game RPCs');
send_messages({ action => 'account.login', username => 'GamePilot', password => $game_pass,
    character_name => 'Miner' });
my $game = receive();
is($game->{player}{id}, $id, 'game login uses account created by website');
ok(!exists $game->{player}{is_admin}, 'game login does not return a website privilege');

# Seed memberships and extra characters in this disposable test database.
my $fixture = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1 });
$fixture->sqlite_busy_timeout(1000);
my $miner = $game->{character}{id};
$fixture->do('INSERT INTO characters (player_id, name) VALUES (?, ?)', undef, $id, 'Trader');
my $trader = $fixture->sqlite_last_insert_rowid;
$fixture->do('INSERT INTO characters (player_id, name) VALUES (?, ?)', undef, $id, 'Explorer');
my $explorer = $fixture->sqlite_last_insert_rowid;
$fixture->do('INSERT INTO characters (player_id, name) VALUES (?, ?)', undef, $other->{result}{player_id}, 'Miner');
my $other_miner = $fixture->sqlite_last_insert_rowid;
# Use the website to create the actual alliance with the Miner online.
my $created = web_call('create_alliance', $token, { character_id => $miner, name => 'ITO' });
ok($created->{ok}, 'website creates alliance for owned character');
my $alliance = $created->{result}{alliance}{id};
is(web_call('admin_accounts', $token)->{error}, 'Skynet administrator required',
    'alliance administration does not confer global administration');
is($created->{result}{alliance}{admin_character_id}, $miner, 'creator becomes administrator');
is($server->active_character($miner)->alliance_id, $alliance, 'live character membership updated');
ok($server->active_character($miner)->alliance_admin, 'live administrator role updated');
is(web_call('create_alliance', $token, { character_id => $miner, name => 'Another' })->{error},
    'Character already belongs to an alliance', 'cannot create another alliance while a member');
is(web_call('create_alliance', $token, { character_id => $trader, name => 'ito' })->{error},
    'Alliance name already in use', 'duplicate case-insensitive name rejected');
is(web_call('create_alliance', $token, { character_id => $other_miner, name => 'Stolen' })->{error},
    'Character not found on this account', 'cannot create alliance using another account character');
$fixture->do('UPDATE characters SET alliance_id = ? WHERE id = ?', undef, $alliance, $trader);
is_deeply(web_call('characters', $token)->{result}, { characters => [
    { id => $explorer, name => 'Explorer', alliance_id => undef, alliance_name => undef, alliance_role => undef },
    { id => $miner, name => 'Miner', alliance_id => $alliance, alliance_name => 'ITO', alliance_role => 'administrator' },
    { id => $trader, name => 'Trader', alliance_id => $alliance, alliance_name => 'ITO', alliance_role => 'member' },
] }, 'owned characters sorted by name with current alliance roles');
is(web_call('alliance_invite', $token, { character_id => $trader, target_character_id => $explorer })->{error},
    'Alliance invitation permission required', 'regular member without grant cannot invite');
$fixture->do('UPDATE characters SET alliance_id = NULL WHERE id = ?', undef, $trader);
is(web_call('characters', $token)->{result}{characters}[2]{alliance_id}, undef,
    'subsequent read reflects membership change');
$fixture->disconnect;
my $status = web_call('alliance_status', $token, { character_id => $miner });
ok(scalar(grep($_ eq 'invite', @{ $status->{result}{alliance}{permissions} })), 'administrator has invitation permission');
is_deeply(web_call('alliance_find_character', $token, { character_id => $miner, name => 'Miner' })->{result}{characters},
    [{ id => $miner, name => 'Miner' }, { id => $other_miner, name => 'Miner' }],
    'exact name lookup distinguishes same-named characters by ID');
my $invitation = web_call('alliance_invite', $token, { character_id => $miner, target_character_id => $other_miner });
ok($invitation->{ok}, 'administrator invites another account');
my $invitation_id = $invitation->{result}{invitation}{id};
is(web_call('alliance_invite', $token, { character_id => $miner, target_character_id => $other_miner })->{error},
    'Invitation already exists', 'duplicate invitation rejected');
ok(!web_call('alliance_invitations', $token, { character_id => $other_miner })->{ok}, 'cannot read foreign invitations');
ok(!web_call('alliance_accept', $token, { character_id => $other_miner, invitation_id => $invitation_id })->{ok},
    'cannot accept foreign character invitation');
is(web_call('alliance_accept', $token, { character_id => $trader, invitation_id => $invitation_id })->{error},
    'Invitation not found', 'another owned character cannot steal invitation');
is(web_call('alliance_decline', $token, { character_id => $trader, invitation_id => $invitation_id })->{error},
    'Invitation not found', 'another owned character cannot decline invitation');
my $decline = web_call('alliance_invite', $token, { character_id => $miner, target_character_id => $trader });
ok($decline->{ok}, 'invite second character');
ok(web_call('alliance_decline', $token, { character_id => $trader, invitation_id => $decline->{result}{invitation}{id} })->{ok},
    'recipient declines invitation');
is_deeply(web_call('alliance_invitations', $token, { character_id => $trader })->{result}{invitations}, [],
    'declined invitation removed');

sub rotate ($session, %overrides) {
    return web_call('change_game_credentials', $session, {
        web_password => $web_pass, game_username => 'NewPilot',
        game_password => $next_pass, %overrides,
    });
}
ok(!rotate(undef)->{ok}, 'unauthenticated credential change rejected');
ok(!rotate($token, web_password => $game_pass)->{ok}, 'wrong website password rejected');
ok(!rotate($token, game_password => $web_pass)->{ok}, 'website password cannot become game password');
ok(!rotate($token, game_password => 'x' x 9)->{ok}, 'short replacement password rejected');
my $rotation = rotate($token, player_id => $other->{result}{player_id});
ok($rotation->{ok}, 'website owner changed game credentials to a 10-character password');
is($rotation->{result}{player_id}, $id, 'forged caller ID cannot target another account');
ok(!$server->connection_count, 'old game session disconnected');
ok(!web_call('details', $token)->{ok}, 'old web session token revoked');
my $fresh = $rotation->{session_token};
is(web_call('details', $fresh)->{result}{game_username}, 'NewPilot', 'new session sees updated game username');
my $other_login = web_call('login', {
    username => 'OtherWeb', password => 'other website passphrase',
});
is(web_call('details', $other_login->{session_token})->{result}{game_username}, 'OtherGame',
    'other account remained unchanged');
is_deeply(web_call('characters', $other_login->{session_token})->{result}, { characters => [
    { id => $other_miner, name => 'Miner', alliance_id => undef, alliance_name => undef, alliance_role => undef },
] }, 'other account sees only its own same-named character');
my $other_token = $other_login->{session_token};
is_deeply(web_call('alliance_invitations', $other_token, { character_id => $other_miner })->{result}{invitations},
    [{ id => $invitation_id, alliance_id => $alliance, alliance_name => 'ITO', invited_by => 'Miner' }],
    'invited account receives only its invitation');
my $join = web_call('alliance_accept', $other_token, { character_id => $other_miner, invitation_id => $invitation_id });
ok($join->{ok}, 'offline character accepts invitation');
is($join->{result}{alliance}{role}, 'member', 'accepted character becomes member');
ok(scalar(grep($_ eq 'asteroid_read', @{ $join->{result}{alliance}{permissions} })), 'default grants applied by game transaction');
is_deeply(web_call('alliance_invitations', $other_token, { character_id => $other_miner })->{result}{invitations}, [],
    'accepted invitation removed');
is(web_call('characters', $other_token)->{result}{characters}[0]{alliance_id}, $alliance,
    'accepted character joins correct alliance');
my $offline_created = web_call('create_alliance', $fresh, {
    character_id => $explorer, name => 'Offline Alliance',
});
ok($offline_created->{ok}, 'website creates alliance for offline character');
is(web_call('characters', $fresh)->{result}{characters}[0]{alliance_role},
    'administrator', 'offline character is administrator');
# Real roster and membership changes affect the selected characters,
# including a member already online in the game client.
my $roster = web_call('alliance_status', $other_token, { character_id => $other_miner });
is_deeply([map { { id => $_->{id}, role => $_->{role} } } @{ $roster->{result}{members} }], [
    { id => $miner, role => 'administrator' }, { id => $other_miner, role => 'member' },
], 'member can see own alliance roster only');
is(web_call('alliance_remove', $other_token, { character_id => $other_miner, target_character_id => $miner })->{error},
    'Alliance administrator required', 'member cannot remove administrator');
is(web_call('alliance_leave', $fresh, { character_id => $miner })->{error},
    'Administrator cannot leave until administration is transferred', 'administrator cannot leave');
is(web_call('alliance_remove', $fresh, { character_id => $miner, target_character_id => $miner })->{error},
    'Cannot remove the administrator', 'administrator cannot remove self');
is(web_call('alliance_remove', $fresh, { character_id => $miner, target_character_id => $explorer })->{error},
    'Target is not a member of this alliance', 'administrator cannot remove a different alliance member');

close $socket;
$socket = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $server->port,
    Proto => 'tcp', Timeout => 3) or BAIL_OUT("Connect failed: $!");
$select = IO::Select->new($socket);
$input = '';
send_messages({ action => 'account.login', username => 'OtherGame',
    password => 'other game passphrase', character_name => 'Miner' });
is(receive()->{character}{id}, $other_miner, 'member now online');
is($server->active_character($other_miner)->alliance_id, $alliance, 'live member initially allied');
my $grant = { character_id => $miner, target_character_id => $other_miner, permission => 'invite' };
is(web_call('alliance_permission_grant', $other_token, { %$grant, character_id => $other_miner, target_character_id => $miner })->{error},
    'Alliance administrator required', 'regular member cannot grant a permission');
is(web_call('alliance_permission_grant', $fresh, { %$grant, target_character_id => $explorer })->{error},
    'Target is not a member of this alliance', 'administrator cannot grant to foreign member');
is(web_call('alliance_permission_revoke', $fresh, { %$grant, target_character_id => $miner })->{error},
    'Administrator permissions are implicit', 'administrator cannot revoke own implicit rights');
is(web_call('alliance_permission_grant', $fresh, { %$grant, permission => 'unknown' })->{error},
    'Unknown alliance permission', 'unknown permission rejected');
ok(web_call('alliance_permission_grant', $fresh, $grant)->{ok}, 'website administrator grants invite permission');
send_messages({ action => 'alliance.status' });
my $with_grant = receive();
ok(scalar(grep($_ eq 'invite', @{ $with_grant->{alliance}{permissions} })), 'live game session sees new permission');
ok(web_call('alliance_permission_revoke', $fresh, $grant)->{ok}, 'website administrator revokes invite permission');
send_messages({ action => 'alliance.status' });
my $without_grant = receive();
ok(!scalar(grep($_ eq 'invite', @{ $without_grant->{alliance}{permissions} })), 'live game session sees revoke');
send_messages({ action => 'standing.list' });
ok(receive()->{ok}, 'member watches standings before change');
my $standing_grant = { %$grant, permission => 'standing_read' };
ok(web_call('alliance_permission_revoke', $fresh, $standing_grant)->{ok}, 'website revokes standing read');
is(receive()->{action}, 'standing.invalidated', 'live watcher receives invalidation after revoke');
send_messages({ action => 'standing.list' });
ok(!receive()->{ok}, 'game lookup denied immediately after revoke');
ok(web_call('alliance_permission_grant', $fresh, $standing_grant)->{ok}, 'website restores standing read');
is(receive()->{action}, 'standing.invalidated', 'live watcher receives invalidation after grant');
send_messages({ action => 'standing.list' });
ok(receive()->{ok}, 'game lookup works again after grant');
my $outside_alliance = $offline_created->{result}{alliance}{id};
my $cross_invite = web_call('alliance_invite', $fresh, {
    character_id => $explorer, target_character_id => $other_miner,
});
ok($cross_invite->{ok}, 'website invites member of another alliance');
my $cross_id = $cross_invite->{result}{invitation}{id};
is_deeply(web_call('alliance_invitations', $other_token, { character_id => $other_miner })->{result}{invitations},
    [{ id => $cross_id, alliance_id => $outside_alliance, alliance_name => 'Offline Alliance', invited_by => 'Explorer' }],
    'allied recipient sees cross-alliance invitation');
is(web_call('alliance_accept', $other_token, { character_id => $other_miner, invitation_id => $cross_id })->{error},
    'Character already belongs to an alliance', 'allied character cannot accept yet');
ok(web_call('alliance_decline', $other_token, { character_id => $other_miner, invitation_id => $cross_id })->{ok},
    'allied character can decline');
is_deeply(web_call('alliance_invitations', $other_token, { character_id => $other_miner })->{result}{invitations},
    [], 'declined invitation disappears');
is($server->active_character($other_miner)->alliance_id, $alliance, 'decline leaves live membership untouched');
is(web_call('alliance_invite', $fresh, { character_id => $miner, target_character_id => $other_miner })->{error},
    'Target already belongs to this alliance', 'same alliance invitation remains forbidden');
$cross_invite = web_call('alliance_invite', $fresh, { character_id => $explorer, target_character_id => $other_miner });
ok($cross_invite->{ok}, 'other alliance can invite again after decline');
$cross_id = $cross_invite->{result}{invitation}{id};
ok(web_call('alliance_leave', $other_token, { character_id => $other_miner })->{ok},
    'online member leaves through website');
is($server->active_character($other_miner)->alliance_id, undef, 'leave clears live membership');
is(web_call('characters', $other_token)->{result}{characters}[0]{alliance_id}, undef, 'leave clears stored membership');
is(web_call('alliance_invitations', $other_token, { character_id => $other_miner })->{result}{invitations}[0]{id},
    $cross_id, 'cross-alliance invitation survives leaving');
ok(web_call('alliance_accept', $other_token, { character_id => $other_miner, invitation_id => $cross_id })->{ok},
    'former member can accept pending cross-alliance invitation');
is($server->active_character($other_miner)->alliance_id, $outside_alliance, 'live character joins new alliance');
ok(web_call('alliance_remove', $fresh, { character_id => $explorer, target_character_id => $other_miner })->{ok},
    'new alliance administrator removes member');
my $again = web_call('alliance_invite', $fresh, { character_id => $miner, target_character_id => $other_miner });
ok($again->{ok}, 'invite former member again');
ok(web_call('alliance_accept', $other_token, { character_id => $other_miner,
    invitation_id => $again->{result}{invitation}{id} })->{ok}, 'former member rejoins');
is($server->active_character($other_miner)->alliance_id, $alliance, 'online acceptance restores membership');
ok(web_call('alliance_remove', $fresh, { character_id => $miner, target_character_id => $other_miner })->{ok},
    'administrator removes online member');
is($server->active_character($other_miner)->alliance_id, undef, 'remove clears live membership of target');
is(web_call('characters', $other_token)->{result}{characters}[0]{alliance_id}, undef, 'remove clears stored membership');
my $remaining = web_call('alliance_status', $fresh, { character_id => $miner });
is_deeply([map { $_->{id} } @{ $remaining->{result}{members} }], [$miner], 'roster no longer contains removed member');
my $verify_db = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1 });
is($verify_db->selectrow_array('SELECT count(*) FROM alliance_permissions WHERE character_id = ?', undef, $other_miner),
    0, 'removed member has no old permission grants');
$verify_db->disconnect;

# Rejoin and transfer authority while both characters are online.
$again = web_call('alliance_invite', $fresh, { character_id => $miner, target_character_id => $other_miner });
ok($again->{ok}, 'invite member for transfer');
ok(web_call('alliance_accept', $other_token, { character_id => $other_miner,
    invitation_id => $again->{result}{invitation}{id} })->{ok}, 'member rejoins for transfer');
ok(web_call('alliance_permission_grant', $fresh, $grant)->{ok}, 'target has explicit grant before promotion');
my ($member_socket, $member_select, $member_input) = ($socket, $select, $input);
$socket = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $server->port,
    Proto => 'tcp', Timeout => 3) or BAIL_OUT("Connect failed: $!");
$select = IO::Select->new($socket);
$input = '';
send_messages({ action => 'account.login', username => 'NewPilot',
    password => $next_pass, character_name => 'Miner' });
is(receive()->{character}{id}, $miner, 'administrator also online');
ok($server->active_character($miner)->alliance_admin, 'old administrator initially has authority');
ok(!$server->active_character($other_miner)->alliance_admin, 'target initially a regular member');
send_messages({ action => 'private.alliance.transfer', target_character_id => $other_miner },
    { action => 'system.ping' });
is_deeply(receive(), { action => 'system.pong' }, 'game port cannot transfer administration');
my $transfer = { character_id => $miner, target_character_id => $other_miner };
is(web_call('alliance_transfer', $other_token, { character_id => $other_miner, target_character_id => $miner })->{error},
    'Alliance administrator required', 'member cannot transfer');
is(web_call('alliance_transfer', $fresh, { %$transfer, target_character_id => $miner })->{error},
    'Cannot transfer administration to yourself', 'self transfer rejected');
is(web_call('alliance_transfer', $fresh, { %$transfer, target_character_id => $explorer })->{error},
    'Target is not a member of this alliance', 'foreign transfer rejected');
my $changed_admin = web_call('alliance_transfer', $fresh, $transfer);
ok($changed_admin->{ok}, 'transfer succeeds through website');
is($changed_admin->{result}{alliance}{id}, $alliance, 'same alliance after transfer');
is($changed_admin->{result}{alliance}{admin_character_id}, $other_miner, 'new administrator recorded');
is_deeply($changed_admin->{result}{alliance}{permissions},
    [qw(asteroid_read asteroid_write presence_read sighting_receive sighting_report standing_read)],
    'former administrator receives default grants only');
ok(!$server->active_character($miner)->alliance_admin, 'live former administrator loses authority');
ok($server->active_character($other_miner)->alliance_admin, 'live new administrator gains authority');
my $new_admin = web_call('alliance_status', $other_token, { character_id => $other_miner });
is($new_admin->{result}{alliance}{role}, 'administrator', 'new administrator sees correct role');
ok(scalar(grep($_ eq 'warranty_write', @{ $new_admin->{result}{alliance}{permissions} })), 'new administrator has implicit grants');
is(web_call('alliance_permission_grant', $fresh, $grant)->{error},
    'Alliance administrator required', 'former administrator cannot grant rights');
is(web_call('alliance_leave', $other_token, { character_id => $other_miner })->{error},
    'Administrator cannot leave until administration is transferred', 'new administrator cannot leave');
ok(web_call('alliance_leave', $fresh, { character_id => $miner })->{ok}, 'former administrator may leave');
is($server->active_character($miner)->alliance_id, undef, 'former administrator live membership clears');
is(web_call('alliance_status', $other_token, { character_id => $other_miner })->{result}{alliance}{id},
    $alliance, 'alliance survives departure');
close $socket;
($socket, $select, $input) = ($member_socket, $member_select, $member_input);

ok($web->logout($fresh)->{ok}, 'website logout');
ok(!web_call('details', $fresh)->{ok}, 'logged-out website token unusable');

my $before_stop = web_call('login', { username => 'WebOwner', password => $web_pass });
ok($before_stop->{ok}, 'unchanged website password still works');
close $socket;
$server->stop;
$server->start;
ok(!web_call('details', $before_stop->{session_token})->{ok}, 'restart invalidates website sessions');
my $after_stop = web_call('login', { username => 'WebOwner', password => $web_pass });
is(web_call('details', $after_stop->{session_token})->{result}{game_username}, 'NewPilot',
    'account and new game credentials survive restart');
$server->stop;

done_testing;
