use v5.36;
use Test::More;
use Digest::SHA qw(sha256_hex);
use JSON::PP ();
use Skynet::Web::Accounts;

# A controllable worker lets us exercise the main-process session logic without
# network sockets, SQLite, password hashing, or sleeps.
{
    package Local::Database;
    sub new ($class) { bless { pending => [] }, $class }
    sub request ($self, $operation, $params, $cb, $settled = undef) {
        push @{ $self->{pending} }, [$operation, $params, $cb, $settled];
        return scalar @{ $self->{pending} };
    }
    sub take ($self) { shift @{ $self->{pending} } }
}
{
    package Local::Server;
    sub new ($class) { bless { db => Local::Database->new }, $class }
    sub database ($self) { $self->{db} }
    sub broadcast ($self, $message, %filter) { push @{ $self->{broadcasts} }, [$message, \%filter] }
    sub invalidate_standing_access ($self, $id) { push @{ $self->{standing_invalidated} }, $id }
    sub active_character ($self, $id) { return $self->{active_characters}{$id} }
    sub begin_membership_change ($self, $id, @others) {
        return 0 if grep { $self->{membership_pending}{$_} } ($id, @others);
        $self->{membership_pending}{$_} = 1 for ($id, @others);
        return 1;
    }
    sub finish_membership_change ($self, $id, $reply, $confirmed, $alliance) {
        delete $self->{membership_pending}{$id};
        push @{ $self->{membership_results} }, [$id, $reply, $confirmed, $alliance];
    }
    sub change_character_retirement ($self, $params, $retire, $cb) {
        $self->database->request($retire ? 'private.admin.retire_character' : 'private.admin.restore_character', $params, $cb);
    }
    sub change_game_credentials ($self, $params, $cb) {
        $self->database->request('rotate', $params, $cb);
    }
}

my $now = 100;
my $server = Local::Server->new;
my $service = Skynet::Web::Accounts->new(server => $server, idle_timeout => 10,
    lifetime => 30, max_sessions => 2, clock => sub { $now });

sub login ($id = 7) {
    my $reply;
    $service->login({ username => 'WebOwner', password => 'website test password' },
        sub ($result) { $reply = $result });
    my ($op, $params, $cb) = @{ $server->database->take };
    is($op, 'private.account.login_web', 'login uses private worker operation');
    $cb->({ ok => 1, result => { player_id => $id, username => 'WebOwner' } });
    return $reply;
}

sub details ($token, $id = 7) {
    my $reply;
    $service->details($token, sub ($result) { $reply = $result });
    if (!$reply) {
        my ($op, $params, $cb) = @{ $server->database->take };
        is($op, 'private.account.web_details', 'details uses private worker operation');
        is_deeply($params, { player_id => $id }, 'details derives player ID from session');
        $cb->({ ok => 1, result => { player_id => $id, game_username => 'Pilot', web_username => 'WebOwner' } });
    }
    return $reply;
}

# Managed signup validates both new passwords before dispatch to the worker.
my %signup = (
    web_username => 'WebOwner', web_password => 'WebTest123',
    game_username => 'Pilot', game_password => 'GameTst123',
);
for my $field (qw(web_password game_password)) {
    my $reply;
    $service->register({ %signup, $field => 'x' x 9 }, sub ($result) { $reply = $result });
    is($reply->{error}, 'New passwords must contain 10-256 characters', "$field rejects 9 characters");
    ok(!defined($server->database->take), "$field rejected before worker dispatch");
}
my $signup_reply;
$service->register(\%signup, sub ($result) { $signup_reply = $result });
my ($signup_op, $signup_params, $signup_cb) = @{ $server->database->take };
is($signup_op, 'private.account.register_managed', 'both 10-character passwords admitted');
is_deeply($signup_params, \%signup, 'both passwords forwarded intact');
$signup_cb->({ ok => 1, result => { player_id => 7, username => 'WebOwner' } });
ok($signup_reply->{ok}, 'signup result returned');

my $first = login();
ok($first->{ok}, 'website login makes a session');
like($first->{session_token}, qr/\A[0-9a-f]{64}\z/, 'opaque 256-bit hex token');
ok(!exists $first->{result}{session_token}, 'cookie token separate from account result');
my $token = $first->{session_token};
my $second = login(8);
isnt($second->{session_token}, $token, 'separate sessions have distinct tokens');
ok(!login()->{ok}, 'session capacity refuses a new login without evicting active sessions');
ok(details($token)->{ok}, 'first session still valid');
ok(details($second->{session_token}, 8)->{ok}, 'second session still valid');
ok(!details('0' x 64)->{ok}, 'forged token rejected');
ok(!details([])->{ok}, 'non-string token rejected');
ok($service->logout($second->{session_token})->{ok}, 'logout succeeds');
ok(!details($second->{session_token})->{ok}, 'logged-out session denied');
ok(details($token)->{ok}, 'logout leaves other session valid');

# Increment time within the idle limit, but do not extend the absolute lifetime.
for (109, 118, 127) {
    $now = $_;
    ok(details($token)->{ok}, 'activity refreshes inactivity timeout');
}
$now = 130;
ok(!details($token)->{ok}, 'absolute expiry despite activity');
$token = login()->{session_token};
$now = 140;
ok(!details($token)->{ok}, 'idle expiry at the limit');

# Global administration always uses the authenticated session's player ID.
# The privilege is not saved in that session.
$token = login()->{session_token};
my $admin_reply;
$service->admin_accounts(undef, sub ($reply) { $admin_reply = $reply });
is($admin_reply->{error}, 'Website login required', 'global administration requires a session');
ok(!defined($server->database->take), 'anonymous admin request never reaches the worker');
$admin_reply = undef;
$service->admin_accounts($token, sub ($reply) { $admin_reply = $reply });
my ($admin_op, $admin_params, $admin_cb) = @{ $server->database->take };
is($admin_op, 'private.admin.accounts', 'account listing uses private worker operation');
is_deeply($admin_params, { player_id => 7 }, 'admin identity comes from the website session');
$admin_cb->({ ok => 0, error => 'Skynet administrator required' });
is($admin_reply->{error}, 'Skynet administrator required', 'worker denial returned');
$admin_reply = undef;
$service->admin_accounts($token, sub ($reply) { $admin_reply = $reply });
($admin_op, $admin_params, $admin_cb) = @{ $server->database->take };
$service->logout($token);
$admin_cb->({ ok => 1, result => { accounts => [{ player_id => 7 }] } });
is($admin_reply->{error}, 'Website login required', 'late admin listing after logout is suppressed');

# The link is a privileged worker operation and only the session chooses the actor.
$token = login()->{session_token};
$admin_reply = undef;
$service->admin_link_character($token, { character_id => 11, vo_character_id => '12345', player_id => 999 },
    sub ($reply) { $admin_reply = $reply });
($admin_op, $admin_params, $admin_cb) = @{ $server->database->take };
is($admin_op, 'private.admin.link_character', 'link uses private worker operation');
is_deeply($admin_params, { player_id => 7, character_id => 11, vo_character_id => 12345 }, 'actor comes from session');
$admin_cb->({ ok => 1, result => {} });
ok($admin_reply->{ok}, 'link acknowledgement returned');
$admin_reply = undef;
$service->admin_link_character($token, { character_id => 11, vo_character_id => '0' }, sub ($reply) { $admin_reply = $reply });
is($admin_reply->{error}, 'Invalid VO character ID', 'invalid VO ID rejected');
ok(!defined($server->database->take), 'invalid link never reaches worker');
$service->logout($token);

# Retirement must authorize the acting website account before any pause or write.
$token = login()->{session_token};
$admin_reply = undef;
$service->admin_retire_character($token, { character_id => 11, player_id => 999 }, sub ($reply) { $admin_reply = $reply });
($admin_op, $admin_params, $admin_cb) = @{ $server->database->take };
is($admin_op, 'private.admin.character_access', 'retirement preflight checks live authority');
is_deeply($admin_params, { player_id => 7, character_id => 11 }, 'retirement derives actor from session');
$admin_cb->({ ok => 0, error => 'Skynet administrator required' });
is($admin_reply->{error}, 'Skynet administrator required', 'preflight denial returned');
ok(!defined($server->database->take), 'unauthorized preflight never pauses or writes');
$service->admin_retire_character($token, { character_id => 0 }, sub ($reply) { $admin_reply = $reply });
is($admin_reply->{error}, 'Invalid character ID', 'invalid retirement ID rejected');
ok(!defined($server->database->take), 'invalid retirement not dispatched');
for my $operation (qw(retire restore)) {
    my $method = 'admin_' . $operation . '_character';
    $admin_reply = undef;
    $service->$method($token, { character_id => 11 }, sub ($reply) { $admin_reply = $reply });
    ($admin_op, $admin_params, $admin_cb) = @{ $server->database->take };
    is($admin_op, 'private.admin.character_access', "$method preflight");
    $admin_cb->({ ok => 1, result => { id => 11 } });
    ($admin_op, $admin_params, $admin_cb) = @{ $server->database->take };
    is($admin_op, 'private.admin.' . $operation . '_character', "$method dispatches trusted write");
    is_deeply($admin_params, { player_id => 7, character_id => 11 }, 'write uses session actor');
    $admin_cb->({ ok => 1, result => {} });
    ok($admin_reply->{ok}, "$method acknowledged");
}
$service->admin_retire_character($token, { character_id => 11 }, sub ($reply) { $admin_reply = $reply });
($admin_op, $admin_params, $admin_cb) = @{ $server->database->take };
$service->logout($token);
$admin_cb->({ ok => 1, result => { id => 11 } });
is($admin_reply->{error}, 'Website login required', 'logout before preflight prevents retirement');
ok(!defined($server->database->take), 'expired preflight does not dispatch write');

# A response arriving after logout cannot return private details.
$token = login()->{session_token};
my $late;
$service->details($token, sub ($reply) { $late = $reply });
my ($op, $params, $cb) = @{ $server->database->take };
$service->logout($token);
$cb->({ ok => 1, result => { player_id => 7 } });
ok(!$late->{ok}, 'late details discarded after logout');

# The trusted session, not a caller-supplied player ID, authorizes rotation.
sub rotate ($token, $cb, $game_password = 'NextTst123') {
    $service->change_game_credentials($token, {
        player_id => 999, web_password => 'website test password',
        game_username => 'PilotNew', game_password => $game_password,
    }, $cb);
}
$token = login()->{session_token};
my $changed;
rotate($token, sub ($reply) { $changed = $reply }, 'x' x 9);
is($changed->{error}, 'New passwords must contain 10-256 characters', 'replacement rejects 9 characters');
ok(!defined($server->database->take), 'short replacement not dispatched');
$changed = undef;
rotate($token, sub ($reply) { $changed = $reply });
($op, $params, $cb) = @{ $server->database->take };
is($op, 'rotate', 'rotation uses trusted server entry point');
is($params->{player_id}, 7, 'forged player ID ignored');
$cb->({ ok => 0, error => 'Website authentication failed' });
ok(!$changed->{ok}, 'failed reauthentication does not rotate token');
ok(details($token)->{ok}, 'old web token remains valid on failed change');

$changed = undef;
rotate($token, sub ($reply) { $changed = $reply });
($op, $params, $cb) = @{ $server->database->take };
$cb->({ ok => 1, result => { player_id => 7, username => 'PilotNew' } });
ok($changed->{ok}, 'successful credential change returned');
my $replacement = $changed->{session_token};
ok(defined($replacement) && $replacement ne $token, 'successful reauthentication issues fresh token');
ok(!details($token)->{ok}, 'old token invalidated');
ok(details($replacement)->{ok}, 'new token still owns same account');

$changed = undef;
rotate($replacement, sub ($reply) { $changed = $reply });
($op, $params, $cb) = @{ $server->database->take };
$service->logout($replacement);
$cb->({ ok => 1, result => { player_id => 7, username => 'PilotNew' } });
ok($changed->{ok}, 'committed change still reports success after logout');
ok(!defined($changed->{session_token}), 'late change cannot recreate logged-out session');

$token = login()->{session_token};
$service->clear_sessions;
ok(!details($token)->{ok}, 'server shutdown clears sessions');

# Email verification mail is only queued after the database commits.
{
    package Local::Mail;
    sub send ($self, $params, $cb) {
        push @{ $self->{messages} }, $params;
        $cb->({ ok => 1 });
        return scalar @{ $self->{messages} };
    }
}
my $mailer = bless { messages => [] }, 'Local::Mail';
$service = Skynet::Web::Accounts->new(server => $server, mail => $mailer,
    website => 'https://skynet.test/');
my $registered;
$service->register(\%signup, sub ($reply) { $registered = $reply });
is($registered->{error}, 'Invalid email address', 'email required with website mail enabled');
ok(!defined($server->database->take), 'missing email is not sent to database');
$registered = undef;
$service->register({ %signup, email => 'pilot@example.org' }, sub ($reply) { $registered = $reply });
($op, $params, $cb) = @{ $server->database->take };
is($op, 'private.account.register_managed', 'email signup uses private operation');
is($params->{email}, 'pilot@example.org', 'pending email passed to database');
is(scalar @{ $mailer->{messages} }, 0, 'no mail before commit');
my $hash = $params->{email_token_hash};
like($hash, qr/\A[0-9a-f]{64}\z/, 'database gets hash');
$cb->({ ok => 1, result => { player_id => 7, username => 'WebOwner' } });
is($registered->{result}{verification_queued}, 1, 'email queued');
my $message = $mailer->{messages}[0];
my ($verifier) = $message->{url} =~ m{\Ahttps://skynet\.test/#verify=([0-9a-f]{64})\z};
ok(defined($verifier), 'fragment link uses configured HTTPS origin');
is(sha256_hex($verifier // ''), $hash, 'only token digest is sent to the database');
ok(!exists $registered->{result}{token}, 'token stays out of account JSON');
my $confirmed;
$service->verify_email({ token => $verifier }, sub ($reply) { $confirmed = $reply });
($op, $params, $cb) = @{ $server->database->take };
is($op, 'private.account.verify_email', 'private redemption operation');
is_deeply($params, { email_token_hash => $hash }, 'redemption hashes token before IPC');
$cb->({ ok => 1, result => {} });
ok($confirmed->{ok}, 'redemption result returned');
$token = login()->{session_token};
my $requested;
$service->request_email($token, {
    player_id => 999, email => 'next@example.org', web_password => 'website test password',
}, sub ($reply) { $requested = $reply });
($op, $params, $cb) = @{ $server->database->take };
is($op, 'private.account.request_email', 'private email request operation');
is($params->{player_id}, 7, 'email change derives player ID from session');
$cb->({ ok => 0, error => 'Website authentication failed' });
ok(!$requested->{ok}, 'wrong website password rejected');
is(scalar @{ $mailer->{messages} }, 1, 'failed change sends no email');

# Reset requests reveal neither the match nor the delivery status.
my $recovery;
$service->request_password_reset({ username => 'WebOwner', email => 'wrong@example.org' },
    sub ($reply) { $recovery = $reply });
($op, $params, $cb) = @{ $server->database->take };
is($op, 'private.account.request_password_reset', 'recovery lookup private');
$cb->({ ok => 1, result => {} });
my $generic = $recovery;
is_deeply($generic, { ok => 1, result => {} }, 'unmatched request generic');
is(scalar @{ $mailer->{messages} }, 1, 'unmatched request sends no mail');
$service->request_password_reset({ username => 'WebOwner', email => 'PILOT@example.org' },
    sub ($reply) { $recovery = $reply });
($op, $params, $cb) = @{ $server->database->take };
my $reset_hash = $params->{reset_token_hash};
like($reset_hash, qr/\A[0-9a-f]{64}\z/, 'only reset token hash goes to worker');
$cb->({ ok => 1, result => { email => 'pilot@example.org' } });
is_deeply($recovery, $generic, 'matching request has identical reply');
my $recovery_message = $mailer->{messages}[1];
is($recovery_message->{to}, 'pilot@example.org', 'send only to stored verified address');
is($recovery_message->{kind}, 'reset', 'reset template selected');
my ($reset_token) = $recovery_message->{url} =~ m{\Ahttps://skynet\.test/#reset=([0-9a-f]{64})\z};
ok(defined($reset_token), 'reset secret in fragment');
is(sha256_hex($reset_token // ''), $reset_hash, 'link token matches stored digest');

# A delayed committed reset revokes every session for its player, but
# never affects other players' sessions on a confirmed success.
my $another_session = login(7)->{session_token};
my $other_player = login(8)->{session_token};
my $reset_result;
$service->reset_password({ token => $reset_token, web_password => 'different website password' },
    sub ($reply) { $reset_result = $reply });
my $settled;
($op, $params, $cb, $settled) = @{ $server->database->take };
is($op, 'private.account.reset_password', 'reset uses private operation');
is_deeply($params, { reset_token_hash => $reset_hash, web_password => 'different website password' }, 'reset IPC has digest and new password');
ok(ref($settled) eq 'CODE', 'settlement retained for late commit');
$cb->({ ok => 0, error => 'Database request timed out' });
ok(!$reset_result->{ok}, 'caller sees timeout');
$settled->({ ok => 1, result => { player_id => 7 } }, 1);
ok(!details($token)->{ok}, 'old target session revoked after delayed commit');
ok(!details($another_session)->{ok}, 'all target sessions revoked');
ok(details($other_player, 8)->{ok}, 'other account unaffected');

my $uncertain = login(7)->{session_token};
$service->reset_password({ token => $reset_token, web_password => 'different website password' },
    sub ($reply) { $reset_result = $reply });
($op, $params, $cb, $settled) = @{ $server->database->take };
$settled->({ ok => 0, error => 'Database IPC failed' }, 0);
$cb->({ ok => 0, error => 'Database IPC failed' });
ok(!details($uncertain)->{ok}, 'uncertain commit fails closed');
ok(!details($other_player, 8)->{ok}, 'unknown target on IPC failure invalidates all website sessions');

# Character context is read through the authenticated account only.
my $characters;
$service->characters(undef, sub ($reply) { $characters = $reply });
ok(!$characters->{ok}, 'character list requires a website session');
ok(!defined($server->database->take), 'no unowned character lookup');
$token = login(7)->{session_token};
$other_player = login(8)->{session_token};
$service->characters($token, sub ($reply) { $characters = $reply });
($op, $params, $cb) = @{ $server->database->take };
is($op, 'private.account.web_characters', 'character list uses private operation');
is_deeply($params, { player_id => 7 }, 'character list derives player from session');
my $character_result = { characters => [{ id => 11, name => 'Pilot' }] };
$cb->({ ok => 1, result => $character_result });
is_deeply($characters->{result}, $character_result, 'owned list returned');
$service->characters($other_player, sub ($reply) { $characters = $reply });
($op, $params, $cb) = @{ $server->database->take };
is_deeply($params, { player_id => 8 }, 'different session reads different player');
$service->logout($other_player);
$cb->({ ok => 1, result => $character_result });
ok(!$characters->{ok}, 'logout before reply prevents character disclosure');
ok(!exists($characters->{result}), 'expired session gets no character data');

# Website creation validates input and checks ownership before pausing live sessions.
my $created;
my $create = { character_id => 11, name => 'ITO', player_id => 99 };
my $on_create = sub ($reply) { $created = $reply };
$service->create_alliance(undef, $create, $on_create);
is($created->{error}, 'Website login required', 'creation requires session');
for my $bad ({ %$create, character_id => 0 }, { %$create, character_id => [] },
    { %$create, name => '  ' }, { %$create, name => 'x' x 65 }, { %$create, name => [] }) {
    $service->create_alliance($token, $bad, $on_create);
    ok(!$created->{ok}, 'invalid alliance fields rejected');
    ok(!defined($server->database->take), 'invalid fields never reach worker');
}
$service->create_alliance($token, $create, $on_create);
($op, $params, $cb) = @{ $server->database->take };
is($op, 'account.character_select', 'ownership checked first');
is_deeply($params, { player_id => 7, character_id => 11 }, 'player derived from session');
ok(!$server->{membership_pending}{11}, 'no membership pause before ownership proof');
$cb->({ ok => 0, error => 'Character not found on this account' });
ok(!$created->{ok}, 'foreign character denied');
ok(!defined($server->database->take), 'foreign character never reaches mutation');
ok(!$server->{membership_pending}{11}, 'foreign character never paused');

$service->create_alliance($token, $create, $on_create);
($op, $params, $cb) = @{ $server->database->take };
$cb->({ ok => 1, result => { id => 11, alliance_id => 5 } });
is($created->{error}, 'Character already belongs to an alliance', 'existing membership rejected');
ok(!defined($server->database->take), 'no duplicate membership write');

$service->create_alliance($token, $create, $on_create);
($op, $params, $cb) = @{ $server->database->take };
$service->logout($token);
$cb->({ ok => 1, result => { id => 11, alliance_id => undef } });
is($created->{error}, 'Website login required', 'logout during ownership check prevents mutation');
ok(!defined($server->database->take), 'no write after session revoked');

$token = login(7)->{session_token};
$service->create_alliance($token, $create, $on_create);
($op, $params, $cb) = @{ $server->database->take };
$cb->({ ok => 1, result => { id => 11, alliance_id => undef } });
($op, $params, $cb, $settled) = @{ $server->database->take };
is($op, 'alliance.create', 'reuse existing alliance transaction');
is_deeply($params, { player_id => 7, character_id => 11, name => 'ITO' }, 'only authorized fields sent');
ok($server->{membership_pending}{11}, 'live membership paused during write');
ok(ref($settled) eq 'CODE', 'settlement retained independently of caller');
$service->create_alliance($token, $create, $on_create);
my (undef, undef, $second_check) = @{ $server->database->take };
$second_check->({ ok => 1, result => { id => 11, alliance_id => undef } });
is($created->{error}, 'Membership change pending', 'concurrent mutation rejected');
ok(!defined($server->database->take), 'no concurrent write');
$cb->({ ok => 0, error => 'Database request timed out' });
ok(!$created->{ok}, 'caller sees timeout');
ok($server->{membership_pending}{11}, 'timeout does not release membership pause');
$service->logout($token);
my $alliance = { id => 5, name => 'ITO', admin_character_id => 11, role => 'administrator' };
my $committed = { ok => 1, result => { alliance => $alliance } };
$settled->($committed, 1);
is_deeply($server->{membership_results}[-1], [11, $committed, 1, $alliance],
    'late commit updates shared membership despite sign-out');
ok(!$server->{membership_pending}{11}, 'settlement releases pause');

$token = login(7)->{session_token};
$service->create_alliance($token, $create, $on_create);
($op, $params, $cb) = @{ $server->database->take };
$cb->({ ok => 1, result => { id => 11, alliance_id => undef } });
($op, $params, $cb, $settled) = @{ $server->database->take };
my $failed = { ok => 0, error => 'Database IPC failed' };
$settled->($failed, 0);
$cb->($failed);
is_deeply($server->{membership_results}[-1], [11, $failed, 0, undef],
    'uncertain commit invalidates live authority');
ok(!$server->{membership_pending}{11}, 'uncertain settlement releases pause');
ok(!$created->{ok}, 'uncertain reply is an error');

# Invitation reads and writes bind the selected character to the session.
for my $case (
    ['alliance_status', 'alliance.status', {}],
    ['alliance_find_character', 'alliance.find_character', { name => 'Trader' }],
    ['alliance_invite', 'alliance.invite', { target_character_id => 12 }],
    ['alliance_invitations', 'alliance.invitations', {}],
    ['alliance_decline', 'alliance.decline', { invitation_id => 17 }],
) {
    my ($method, $operation, $fields) = @$case;
    $service->$method($token, { character_id => 11, player_id => 99, %$fields }, $on_create);
    ($op, $params, $cb, $settled) = @{ $server->database->take };
    is($op, $operation, "$method reuses worker operation");
    is_deeply($params, { player_id => 7, character_id => 11, %$fields }, 'only authorized identity and fields');
    ok(!$settled, 'non-membership operation does not pause live sessions');
    $cb->({ ok => 1, result => {} });
    ok($created->{ok}, 'reply returned');
    $service->$method(undef, { character_id => 11, %$fields }, $on_create);
    is($created->{error}, 'Website login required', 'session required');
    ok(!defined $server->database->take, 'no unauthorized worker request');
}
$service->alliance_invite($token, { character_id => 11, target_character_id => 'bad' }, $on_create);
is($created->{error}, 'Invalid target_character_id', 'invalid invitation target rejected');
$service->alliance_decline($token, { character_id => 11, invitation_id => 0 }, $on_create);
is($created->{error}, 'Invalid invitation_id', 'invalid invitation ID rejected');
ok(!defined $server->database->take, 'invalid IDs never reach worker');
$service->alliance_accept($token, { character_id => 11, invitation_id => 17 }, $on_create);
($op, $params, $cb) = @{ $server->database->take };
is($op, 'account.character_select', 'accept verifies ownership before pause');
$cb->({ ok => 0, error => 'Character not found on this account' });
ok(!$created->{ok} && !$server->{membership_pending}{11}, 'foreign accept cannot pause character');
ok(!defined $server->database->take, 'no foreign mutation');
$service->alliance_accept($token, { character_id => 11, invitation_id => 17 }, $on_create);
($op, $params, $cb) = @{ $server->database->take };
$cb->({ ok => 1, result => { id => 11, alliance_id => undef } });
($op, $params, $cb, $settled) = @{ $server->database->take };
is($op, 'alliance.accept', 'accept reuses game transaction');
is_deeply($params, { player_id => 7, character_id => 11, invitation_id => 17 }, 'accept uses session owner');
ok($server->{membership_pending}{11}, 'accept pauses live delivery');
my $joined = { ok => 1, result => { alliance => { %$alliance, role => 'member' } } };
$service->logout($token);
$settled->($joined, 1);
$cb->($joined);
is($created->{error}, 'Website login required', 'no reply data after sign-out');
is_deeply($server->{membership_results}[-1], [11, $joined, 1, $joined->{result}{alliance}],
    'accepted membership still applied to live character');
ok(!$server->{membership_pending}{11}, 'accept releases membership pause');
# Check authority and roster membership before locking a removal target.
$token = login(7)->{session_token};
my $remove_fields = { character_id => 11, target_character_id => 12, player_id => 99 };
$service->alliance_remove(undef, $remove_fields, $on_create);
is($created->{error}, 'Website login required', 'removal requires website session');
$service->alliance_remove($token, $remove_fields, $on_create);
($op, $params, $cb) = @{ $server->database->take };
is($op, 'alliance.status', 'remove checks current roster before pausing target');
is_deeply($params, { player_id => 7, character_id => 11 }, 'status checks authenticated owner only');
$cb->({ ok => 1, result => { alliance => { %$alliance, role => 'member' }, members => [] } });
is($created->{error}, 'Alliance administrator required', 'regular member cannot remove');
ok(!$server->{membership_pending}{12}, 'unauthorized removal never pauses target');
ok(!defined $server->database->take, 'no unauthorized write');

my $roster = { ok => 1, result => { alliance => $alliance, members => [
    { id => 11, role => 'administrator' }, { id => 12, role => 'member' },
] } };
$service->alliance_remove($token, { %$remove_fields, target_character_id => 99 }, $on_create);
($op, $params, $cb) = @{ $server->database->take };
$cb->($roster);
is($created->{error}, 'Target is not a member of this alliance', 'foreign target denied');
ok(!$server->{membership_pending}{99}, 'foreign target never paused');
ok(!defined $server->database->take, 'foreign target never reaches mutation');
$service->alliance_remove($token, { %$remove_fields, target_character_id => 11 }, $on_create);
($op, $params, $cb) = @{ $server->database->take };
$cb->($roster);
is($created->{error}, 'Cannot remove the administrator', 'administrator cannot remove self');
ok(!defined $server->database->take, 'self-removal never reaches mutation');

$service->alliance_remove($token, $remove_fields, $on_create);
($op, $params, $cb) = @{ $server->database->take };
$service->logout($token);
$cb->($roster);
is($created->{error}, 'Website login required', 'session revoked during preflight');
ok(!defined $server->database->take, 'no removal after logout');

$token = login(7)->{session_token};
$service->alliance_remove($token, $remove_fields, $on_create);
($op, $params, $cb) = @{ $server->database->take };
$cb->($roster);
($op, $params, $cb, $settled) = @{ $server->database->take };
is($op, 'alliance.remove', 'uses same game removal transaction');
is_deeply($params, { player_id => 7, character_id => 11, target_character_id => 12 }, 'remove uses trusted caller ID');
ok($server->{membership_pending}{12} && !$server->{membership_pending}{11},
    'only removal target is paused');
$cb->({ ok => 0, error => 'Database request timed out' });
ok($server->{membership_pending}{12}, 'timeout retains target pause until settlement');
$settled->($roster, 1);
is_deeply($server->{membership_results}[-1], [12, $roster, 1, undef],
    'removal clears target instead of applying administrator alliance');
ok(!$server->{membership_pending}{12}, 'removal releases target pause');

$service->alliance_leave($token, { character_id => 11 }, $on_create);
($op, $params, $cb) = @{ $server->database->take };
is($op, 'account.character_select', 'leave checks ownership');
$cb->({ ok => 1, result => { id => 11, alliance_id => 5, admin_character_id => 11 } });
is($created->{error}, 'Administrator cannot leave until administration is transferred', 'administrator leave denied');
ok(!defined $server->database->take, 'no administrator leave mutation');
$service->alliance_leave($token, { character_id => 12 }, $on_create);
($op, $params, $cb) = @{ $server->database->take };
$cb->({ ok => 1, result => { id => 12, alliance_id => 5, admin_character_id => 11 } });
($op, $params, $cb, $settled) = @{ $server->database->take };
is($op, 'alliance.leave', 'member leave uses existing worker operation');
ok($server->{membership_pending}{12}, 'leaving character paused');
my $left = { ok => 1, result => { alliance => undef, members => [] } };
$settled->($left, 1);
$cb->($left);
is_deeply($server->{membership_results}[-1], [12, $left, 1, undef], 'leave clears confirmed membership');
ok($created->{ok} && !$server->{membership_pending}{12}, 'leave succeeds and releases pause');

# Permission changes check the current administrator and target.
my $permission_fields = { character_id => 11, target_character_id => 12, permission => 'invite', player_id => 99 };
my $permission_roster = { ok => 1, result => { alliance => { %$alliance,
    permissions => ['invite', 'standing_read', 'warranty_write'] }, members => $roster->{result}{members} } };
$service->alliance_permission_grant(undef, $permission_fields, $on_create);
is($created->{error}, 'Website login required', 'permission change requires session');
$service->alliance_permission_grant($token, { %$permission_fields, permission => [] }, $on_create);
is($created->{error}, 'Invalid permission', 'invalid permission rejected');
ok(!defined $server->database->take, 'invalid permission not dispatched');
$service->alliance_permission_grant($token, $permission_fields, $on_create);
($op, $params, $cb) = @{ $server->database->take };
is($op, 'alliance.status', 'preflight uses current roster');
is_deeply($params, { player_id => 7, character_id => 11 }, 'preflight uses trusted owner');
$cb->({ ok => 1, result => { alliance => { %$alliance, role => 'member' }, members => [] } });
is($created->{error}, 'Alliance administrator required', 'regular member cannot grant');
ok(!defined $server->database->take, 'unauthorized grant never dispatched');
for my $case (
    [{ %$permission_fields, target_character_id => 99 }, 'Target is not a member of this alliance'],
    [{ %$permission_fields, target_character_id => 11 }, 'Administrator permissions are implicit'],
    [{ %$permission_fields, permission => 'unknown' }, 'Unknown alliance permission'],
) {
    my ($fields, $error) = @$case;
    $service->alliance_permission_revoke($token, $fields, $on_create);
    ($op, $params, $cb) = @{ $server->database->take };
    $cb->($permission_roster);
    is($created->{error}, $error, 'invalid permission change rejected');
    ok(!defined $server->database->take, 'invalid permission change never dispatched');
}
$service->alliance_permission_grant($token, $permission_fields, $on_create);
($op, $params, $cb) = @{ $server->database->take };
$cb->($permission_roster);
($op, $params, $cb, $settled) = @{ $server->database->take };
is($op, 'alliance.permission_grant', 'grant uses game transaction');
is_deeply($params, { player_id => 7, character_id => 11, target_character_id => 12, permission => 'invite' },
    'grant dispatches authorized identity and fields');
ok(!$settled, 'ordinary invitation grant needs no standing invalidation');
$cb->($permission_roster);
ok($created->{ok}, 'ordinary grant succeeds');
$service->alliance_permission_revoke($token, { %$permission_fields, permission => 'standing_read' }, $on_create);
($op, $params, $cb) = @{ $server->database->take };
$cb->($permission_roster);
($op, $params, $cb, $settled) = @{ $server->database->take };
is($op, 'alliance.permission_revoke', 'revoke uses game transaction');
ok(ref($settled) eq 'CODE', 'standing revoke retains settlement');
ok(!$server->{membership_pending}{12}, 'permission change does not pause membership');
$cb->({ ok => 0, error => 'Database request timed out' });
$service->logout($token);
$settled->($permission_roster, 1);
is_deeply($server->{standing_invalidated}, [12], 'late revoke invalidates target even after logout');
$token = login(7)->{session_token};
$service->alliance_permission_grant($token, { %$permission_fields, permission => 'warranty_write' }, $on_create);
($op, $params, $cb) = @{ $server->database->take };
$cb->($permission_roster);
($op, $params, $cb, $settled) = @{ $server->database->take };
$settled->({ ok => 0, error => 'Database IPC failed' }, 0);
$cb->({ ok => 0, error => 'Database IPC failed' });
is_deeply($server->{standing_invalidated}, [12, 12], 'uncertain permission commit invalidates cached access');
# Both sides of a transfer must remain paused until the worker settles.
my $transfer_fields = { character_id => 11, target_character_id => 12, player_id => 99 };
$service->alliance_transfer(undef, $transfer_fields, $on_create);
is($created->{error}, 'Website login required', 'transfer requires website session');
$service->alliance_transfer($token, { %$transfer_fields, target_character_id => [] }, $on_create);
is($created->{error}, 'Invalid target_character_id', 'invalid transfer target rejected');
ok(!defined $server->database->take, 'invalid target not dispatched');
for my $case (
    [$transfer_fields, { ok => 1, result => { alliance => { %$alliance, role => 'member' }, members => [] } },
        'Alliance administrator required'],
    [{ %$transfer_fields, target_character_id => 11 }, $roster, 'Cannot transfer administration to yourself'],
    [{ %$transfer_fields, target_character_id => 99 }, $roster, 'Target is not a member of this alliance'],
) {
    my ($fields, $status, $error) = @$case;
    $service->alliance_transfer($token, $fields, $on_create);
    ($op, $params, $cb) = @{ $server->database->take };
    is($op, 'alliance.status', 'transfer checks current status');
    is_deeply($params, { player_id => 7, character_id => 11 }, 'transfer preflight uses trusted owner');
    $cb->($status);
    is($created->{error}, $error, 'invalid transfer denied');
    ok(!defined $server->database->take, 'invalid transfer never dispatched');
}
$server->begin_membership_change(12);
$service->alliance_transfer($token, $transfer_fields, $on_create);
($op, $params, $cb) = @{ $server->database->take };
$cb->($roster);
is($created->{error}, 'Membership change pending', 'busy target prevents transfer');
ok(!$server->{membership_pending}{11} && $server->{membership_pending}{12}, 'failed transfer acquires neither pause');
ok(!defined $server->database->take, 'busy transfer never dispatched');
delete $server->{membership_pending}{12};
$service->alliance_transfer($token, $transfer_fields, $on_create);
($op, $params, $cb) = @{ $server->database->take };
$cb->($roster);
($op, $params, $cb, $settled) = @{ $server->database->take };
is($op, 'private.alliance.transfer', 'transfer uses a website-only worker operation');
is_deeply($params, { player_id => 7, character_id => 11, target_character_id => 12 }, 'transfer uses trusted identity');
ok($server->{membership_pending}{11} && $server->{membership_pending}{12}, 'both characters paused');
$cb->({ ok => 0, error => 'Database request timed out' });
ok($server->{membership_pending}{11} && $server->{membership_pending}{12}, 'timeout retains both pauses');
$service->logout($token);
my $transferred = { ok => 1, result => { alliance => { %$alliance, role => 'member', admin_character_id => 12 } } };
$settled->($transferred, 1);
is_deeply([@{ $server->{membership_results} }[-2, -1]], [
    [11, $transferred, 1, $transferred->{result}{alliance}],
    [12, $transferred, 1, $transferred->{result}{alliance}],
], 'late settlement updates both roles after logout');
ok(!$server->{membership_pending}{11} && !$server->{membership_pending}{12}, 'both pauses released');

$token = login(7)->{session_token};
$service->alliance_transfer($token, $transfer_fields, $on_create);
($op, $params, $cb) = @{ $server->database->take };
$cb->($roster);
($op, $params, $cb, $settled) = @{ $server->database->take };
my $uncertain_transfer = { ok => 0, error => 'Database IPC failed' };
$settled->($uncertain_transfer, 0);
$cb->($uncertain_transfer);
is_deeply([@{ $server->{membership_results} }[-2, -1]], [
    [11, $uncertain_transfer, 0, undef], [12, $uncertain_transfer, 0, undef],
], 'uncertain transfer invalidates both memberships');
ok(!$server->{membership_pending}{11} && !$server->{membership_pending}{12}, 'uncertain settlement releases both pauses');

# Settings use only the authenticated website owner, and notifications
# survive timeout and logout without leaking preference values.
$service->settings_get(undef, {}, $on_create);
is($created->{error}, 'Website login required', 'settings read requires session');
$service->settings_set(undef, { name => 'show_public_chat', value => 0 }, $on_create);
is($created->{error}, 'Website login required', 'settings write requires session');
$service->settings_get($token, { character_id => 12, player_id => 99 }, $on_create);
($op, $params, $cb) = @{ $server->database->take };
is($op, 'settings.get', 'settings read uses worker');
is_deeply($params, { player_id => 7, character_id => 12 }, 'settings read uses trusted owner');
my $settings_snapshot = { ok => 1, result => { character_id => 12,
    account => { show_public_chat => 1, show_alliance_chat => 1 },
    character => { show_target_standing => 1 } } };
$cb->($settings_snapshot);
is_deeply($created, $settings_snapshot, 'settings snapshot reaches website');
for my $case (
    [{ name => 'game_password', value => 1 }, 'Unknown setting for this scope'],
    [{ name => 'show_target_standing', value => 0 }, 'Unknown setting for this scope'],
    [{ character_id => 12, name => 'show_public_chat', value => 0 }, 'Unknown setting for this scope'],
    [{ name => 'show_public_chat', value => [] }, 'Setting value must be 0 or 1'],
    [{ character_id => undef, name => 'show_target_standing', value => 0 }, 'Invalid character ID'],
) {
    my ($fields, $error) = @$case;
    $service->settings_set($token, $fields, $on_create);
    is($created->{error}, $error, 'invalid setting rejected');
    ok(!defined $server->database->take, 'invalid setting not dispatched');
}
$service->settings_set($token, { name => 'show_public_chat', value => JSON::PP::false, player_id => 99 }, $on_create);
($op, $params, $cb, $settled) = @{ $server->database->take };
is($op, 'private.settings.set', 'settings use private write');
is_deeply($params, { player_id => 7, name => 'show_public_chat', value => 0 }, 'account scope and normalized value');
ok(!$server->{broadcasts}, 'no event before settlement');
my $saved_setting = { ok => 1, result => {} };
$settled->($saved_setting, 1);
$cb->($saved_setting);
is_deeply($server->{broadcasts}[-1], [
    { action => 'settings.invalidated', scope => 'account' },
    { player_id => 7, require_character => 1 }
], 'account setting invalidates only owner');
$service->settings_set($token, { character_id => 12, name => 'show_target_standing', value => 0 }, $on_create);
($op, $params, $cb, $settled) = @{ $server->database->take };
is_deeply($params, { player_id => 7, character_id => 12, name => 'show_target_standing', value => 0 }, 'character scope is explicit');
$cb->({ ok => 0, error => 'Database request timed out' });
$service->logout($token);
$settled->($saved_setting, 1);
is_deeply($server->{broadcasts}[-1], [
    { action => 'settings.invalidated', scope => 'character' },
    { player_id => 7, character_id => 12, require_character => 1 }
], 'late write notifies only the selected owned character after logout');
$token = login(7)->{session_token};
$service->settings_set($token, { character_id => 99, name => 'show_target_standing', value => 1 }, $on_create);
($op, $params, $cb, $settled) = @{ $server->database->take };
my $foreign_settings = { ok => 0, error => 'Character not found on this account' };
$settled->($foreign_settings, 1);
$cb->($foreign_settings);
is(scalar @{ $server->{broadcasts} }, 2, 'confirmed rejected write sends no event');
$service->settings_set($token, { name => 'show_public_chat', value => 1 }, $on_create);
($op, $params, $cb, $settled) = @{ $server->database->take };
my $uncertain_settings = { ok => 0, error => 'Database IPC failed' };
$settled->($uncertain_settings, 0);
$cb->($uncertain_settings);
is_deeply($server->{broadcasts}[-1], [
    { action => 'settings.invalidated', scope => 'account' },
    { player_id => 7, require_character => 1 }
], 'uncertain write invalidates cache');

done_testing;
