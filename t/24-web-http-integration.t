use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib";
use Skynet::TestWire qw(frame_message has_frame take_message);
use IO::Socket::INET;
use IO::Select;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use Skynet::Protocol;
use MIME::Base64 qw(decode_base64);
use Digest::SHA qw(sha256_hex);
use DBI;
use Skynet::Server;

my $dir = tempdir(CLEANUP => 1);
my $path = "$dir/http.sqlite3";
my $server = Skynet::Server->new(host => '0.0.0.0', port => 0, web_port => 0,
    web_origin => 'https://skynet.test', database_path => $path,
    mail_command => [$^X, '-e', '
        binmode STDIN;
        local $/;
        my $message = <STDIN>;
        open my $out, ">:raw", "$ARGV[0].tmp" or die $!;
        print {$out} $message;
        close $out or die $!;
        rename "$ARGV[0].tmp", $ARGV[0] or die $!;
    ', "$dir/mail"]);
$server->start;
ok($server->web_port > 0, 'optional HTTP listener started');
isnt($server->port, $server->web_port, 'HTTP and game listener ports are separate');

sub wait_until ($condition) {
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 6;
    while (!$condition->()) {
        return 0 if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $server->loop->run_once(10);
    }
    return 1;
}

sub peer ($port) {
    my $socket = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $port,
        Proto => 'tcp', Timeout => 3) or BAIL_OUT("Connect failed: $!");
    return $socket;
}

# Send actual HTTP/1.1 bytes. TLS is terminated at the future reverse proxy;
# these fixture headers represent the proxy's overwritten values.
sub request ($method, $target, $fields = undef, %overrides) {
    my $sock = peer($server->web_port);
    my $body = defined($fields) ? Skynet::Protocol::encode($fields) : '';
    my %headers = (
        Host => 'skynet.test', Connection => 'close',
        'X-Forwarded-Proto' => 'https', 'X-Real-IP' => '192.0.2.1',
        'Content-Type' => 'application/json', 'Content-Length' => length($body),
        Origin => 'https://skynet.test', 'X-Skynet-CSRF' => '1',
        %overrides,
    );
    my $wire = "$method $target HTTP/1.1\r\n" .
        join('', map { "$_: $headers{$_}\r\n" } grep { defined $headers{$_} } keys %headers) .
        "\r\n" . $body;
    is(syswrite($sock, $wire), length($wire), 'complete HTTP request sent');
    my $select = IO::Select->new($sock);
    my $input = '';
    my $eof = 0;
    wait_until(sub {
        if (!$eof && $select->can_read(0)) {
            my $n = sysread($sock, my $bytes, 8192);
            BAIL_OUT('HTTP read failed') unless defined $n;
            if ($n) { $input .= $bytes }
            else { $eof = 1 }
        }
        return $eof;
    }) or BAIL_OUT('HTTP request did not finish');
    close $sock;
    my ($head, $body_bytes) = split /\r\n\r\n/, $input, 2;
    my ($status) = $head =~ /\AHTTP\/1\.[01] ([0-9]{3})/;
    BAIL_OUT('Malformed HTTP response') unless defined($status) && defined($body_bytes);
    my ($cookie) = $head =~ /^set-cookie:\s*([^;\r\n]+);/im;
    my $response = $body_bytes;
    if ($head =~ /^content-type:\s*application\/json/im) {
        $response = eval { Skynet::Protocol::decode($body_bytes) } or BAIL_OUT('Expected JSON response');
    }
    return { status => 0 + $status, head => $head, cookie => $cookie, body => $response };
}

my $page = request('GET', '/', undef, Origin => undef);
is($page->{status}, 200, 'real listener serves account page');
like($page->{head}, qr/^content-type: text\/html; charset=utf-8/im, 'page MIME type on wire');
like($page->{head}, qr/^content-security-policy:.*form-action 'none'/im, 'page CSP on wire');
like($page->{body}, qr/<title>Skynet \| Player account<\/title>/, 'HTML response body');
ok(!defined($page->{cookie}), 'page does not issue a session');
my $script = request('GET', '/assets/account.js', undef, Origin => undef);
is($script->{status}, 200, 'real listener serves script');
like($script->{head}, qr/^content-type: application\/javascript/im, 'script MIME type on wire');
my $style = request('GET', '/assets/account.css', undef, Origin => undef);
is($style->{status}, 200, 'real listener serves stylesheet');
like($style->{head}, qr/^content-type: text\/css/im, 'stylesheet MIME type on wire');

my $signup = {
    web_username => 'WebPilot', web_password => 'WebTest123',
    game_username => 'GamePilot', game_password => 'GameTst123', email => 'pilot@example.org',
};
is(request('POST', '/api/account/register', $signup, Origin => 'https://intergalactic-trade.org')->{status},
    403, 'real listener rejects cross-origin signup');
my %missing_email = %$signup;
delete $missing_email{email};
is(request('POST', '/api/account/register', \%missing_email)->{status}, 400, 'signup requires email');
is(request('POST', '/api/account/register', { %$signup, email => 'invalid' })->{status}, 400, 'invalid email rejected');
my $created = request('POST', '/api/account/register', $signup);
is($created->{status}, 201, 'real HTTP signup');
is($created->{body}{result}{verification_queued}, 1, 'verification was queued');

sub take_email_token ($recipient, $purpose = 'verify') {
    wait_until(sub { -f "$dir/mail" }) or BAIL_OUT('Verification mail not captured');
    open my $fh, '<:raw', "$dir/mail" or die $!;
    my $mail = do { local $/; <$fh> };
    close $fh;
    unlink "$dir/mail" or die $!;
    like($mail, qr/To: <\Q$recipient\E>/, 'verification mail recipient');
    my ($encoded) = $mail =~ /Content-Type: text\/plain[^\r]*\r\nContent-Transfer-Encoding: base64\r\n\r\n(.*?)--skynet_multipart_alternative/s;
    my ($token) = decode_base64($encoded // '') =~ m{https://skynet\.test/#\Q$purpose\E=([0-9a-f]{64})};
    ok(defined($token), 'email contains verification token at configured HTTPS origin');
    return $token // BAIL_OUT('No verification token in message');
}
my $token = take_email_token($signup->{email});
my $inspect = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1, PrintError => 0 });
my ($stored) = $inspect->selectrow_array('SELECT token_hash FROM player_web_email');
is($stored, sha256_hex($token), 'only hash stored');
ok(!exists $created->{body}{result}{token}, 'verification secret not returned in registration JSON');

ok($created->{body}{ok}, 'managed account created');
my $id = $created->{body}{result}{player_id};
ok($id, 'persistent account ID returned');
ok(!defined($created->{cookie}), 'signup does not log in');

my $login = request('POST', '/api/account/login', {
    username => 'WebPilot', password => $signup->{web_password},
});
is($login->{status}, 200, 'website authentication over HTTP');
my $cookie = $login->{cookie};
like($cookie, qr/\A__Host-skynet_session=[0-9a-f]{64}\z/, 'opaque cookie returned');
like($login->{head}, qr/^set-cookie:.*; Secure; HttpOnly; SameSite=Strict\r?$/im, 'secure cookie flags on wire');
ok(!exists($login->{body}{session_token}), 'session token not in HTTP JSON');
is(request('GET', '/api/account', undef, Origin => undef)->{status}, 401, 'unauthenticated details denied');
my $details = request('GET', '/api/account', undef, Cookie => $cookie, Origin => undef);
is_deeply($details->{body}{result}, {
    player_id => $id, web_username => 'WebPilot', game_username => 'GamePilot', email => undef, pending_email => $signup->{email}, is_admin => 0,
}, 'HTTP details from real database');
# The service-wide role is read from the database on each request and
# cannot be changed over HTTP. An existing session sees grant and revoke.
my %admin_headers = (Cookie => $cookie, 'X-Real-IP' => '192.0.2.91');
is(request('GET', '/api/admin/accounts', undef, 'X-Real-IP' => '192.0.2.91')->{status},
    401, 'administrator list requires website session');
is(request('GET', '/api/admin/accounts', undef, %admin_headers)->{status}, 403,
    'ordinary account cannot list all accounts');
is(request('POST', '/api/account/register', { %$signup, is_admin => 1 },
    'X-Real-IP' => '192.0.2.91')->{status}, 400, 'signup cannot supply administrator flag');
is(request('GET', '/api/admin/accounts?player_id=1', undef, %admin_headers)->{status}, 404,
    'administrator caller cannot be chosen through query string');
is(request('POST', '/api/admin/accounts', {}, %admin_headers)->{status}, 405,
    'account list is read only');
my $operator = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1 });
$operator->sqlite_busy_timeout(1000);
$operator->do('UPDATE player_web_credentials SET is_admin = 1 WHERE player_id = ?', undef, $id);
is(request('GET', '/api/account', undef, %admin_headers)->{body}{result}{is_admin}, 1,
    'existing session sees newly granted privilege');
my $admin_list = request('GET', '/api/admin/accounts', undef, %admin_headers);
is($admin_list->{status}, 200, 'administrator can list accounts');
is_deeply($admin_list->{body}{result}{accounts}, [
    { player_id => $id, web_username => 'WebPilot', game_username => 'GamePilot', is_admin => 1 },
], 'administrator listing contains no email, password or token');
is(request('GET', '/api/admin/accounts', undef, %admin_headers, Origin => 'https://other.test')->{status},
    403, 'administrator list rejects foreign origin');
$operator->do('UPDATE player_web_credentials SET is_admin = 0 WHERE player_id = ?', undef, $id);
$operator->disconnect;
is(request('GET', '/api/admin/accounts', undef, %admin_headers)->{status}, 403,
    'revocation denies existing session without restart');
is(request('GET', '/api/account', undef, %admin_headers)->{body}{result}{is_admin}, 0,
    'own details reflect revoked privilege');
is(request('GET', '/api/account/characters', undef, Origin => undef)->{status}, 401,
    'unauthenticated character list denied');
is_deeply(request('GET', '/api/account/characters', undef, Cookie => $cookie)->{body}{result},
    { characters => [] }, 'new website account has no characters');

is(request('GET', '/api/account/email/verify')->{status}, 405, 'GET cannot redeem a token');
is(request('POST', '/api/account/email/verify', { token => $token }, Origin => 'https://other.test')->{status}, 403, 'cross-origin verification rejected');
is(request('POST', '/api/account/email/verify', { token => '0' x 64 })->{status}, 400, 'unknown token rejected');
my $verified = request('POST', '/api/account/email/verify', { token => $token });
is($verified->{status}, 200, 'token redeemed without website session');
is_deeply($verified->{body}{result}, {}, 'verification does not expose account data');
ok(!defined($verified->{cookie}), 'verification does not log in');
is(request('POST', '/api/account/email/verify', { token => $token })->{status}, 400, 'token cannot be reused');
is(request('GET', '/api/account', undef, Cookie => $cookie)->{body}{result}{email}, $signup->{email},
    'verified address returned only to authenticated account');
is(request('POST', '/api/account/email', { email => 'new@example.org', web_password => $signup->{web_password} })->{status},
    401, 'email changes require session');
my $email_change = { email => 'new@example.org', web_password => $signup->{web_password} };
is(request('POST', '/api/account/email', { %$email_change, web_password => 'wrong' }, Cookie => $cookie)->{status},
    403, 'email change requires website password');
is(request('POST', '/api/account/email', $email_change, Cookie => $cookie)->{status}, 200, 'email replacement staged');
my $first = take_email_token($email_change->{email});
my $pending = request('GET', '/api/account', undef, Cookie => $cookie)->{body}{result};
is($pending->{email}, $signup->{email}, 'old verified address retained while pending');
is($pending->{pending_email}, $email_change->{email}, 'new address is pending');
is(request('POST', '/api/account/email', $email_change, Cookie => $cookie)->{status}, 200, 'resend staged');
my $second = take_email_token($email_change->{email});
isnt($second, $first, 'resend generates new token');
is(request('POST', '/api/account/email/verify', { token => $first })->{status}, 400, 'superseded link fails');
$inspect->do('UPDATE player_web_email SET expires_at = ?', undef, time - 1);
is(request('POST', '/api/account/email/verify', { token => $second })->{status}, 400, 'expired link fails');
is(request('GET', '/api/account', undef, Cookie => $cookie)->{body}{result}{email}, $signup->{email},
    'expired replacement does not change verified address');
$inspect->disconnect;

# Log in through the existing game listener using the credentials created
# by the private web API. Rotation must revoke that connection.
my $game = peer($server->port);
my $frame = frame_message({ action => 'account.login',
    username => 'GamePilot', password => $signup->{game_password}, character_name => 'Pilot', vo_character_id => 12345, faction_id => 3, guild_tag => 'FAMY' });
is(syswrite($game, $frame), length($frame), 'game login sent');
my $select = IO::Select->new($game);
my $input = '';
ok(wait_until(sub {
    if ($select->can_read(0)) {
        my $n = sysread($game, my $bytes, 4096);
        BAIL_OUT('Unexpected game disconnect') unless $n;
        $input .= $bytes;
    }
    return has_frame($input);
}), 'game login replied') or BAIL_OUT('No game login result');
my $logged_in = take_message(\$input);
is($logged_in->{player}{id}, $id, 'website signup authenticates on the public game listener');
is_deeply(request('GET', '/api/account/characters', undef, Cookie => $cookie)->{body}{result},
    { characters => [{ id => $logged_in->{character}{id}, name => 'Pilot', vo_character_id => 12345,
        alliance_id => undef, alliance_name => undef, alliance_role => undef, faction_id => 3, guild_tag => 'FAMY' }] },
    'game login links a character visible on website');
my $alliance_fields = { character_id => $logged_in->{character}{id}, name => 'HTTP Alliance' };
is(request('POST', '/api/alliance/create', $alliance_fields, 'X-Real-IP' => '192.0.2.31')->{status},
    401, 'alliance create requires cookie on real HTTP listener');
my $alliance_response = request('POST', '/api/alliance/create', $alliance_fields, Cookie => $cookie, 'X-Real-IP' => '192.0.2.31');
is($alliance_response->{status}, 201, 'real HTTP alliance creation succeeds');
my $created_alliance = $alliance_response->{body}{result}{alliance};
is_deeply($created_alliance, { id => $created_alliance->{id}, name => 'HTTP Alliance',
    admin_character_id => $logged_in->{character}{id}, role => 'administrator' }, 'safe alliance response');
is(request('GET', '/api/account/characters', undef, Cookie => $cookie, 'X-Real-IP' => '192.0.2.31')
    ->{body}{result}{characters}[0]{alliance_id}, $created_alliance->{id}, 'website sees new alliance');
is($server->active_character($logged_in->{character}{id})->alliance_id, $created_alliance->{id},
    'game connection immediately has new alliance');
is(request('POST', '/api/alliance/create', { %$alliance_fields, name => 'Another' }, Cookie => $cookie,
    'X-Real-IP' => '192.0.2.31')->{status}, 409, 'same character cannot create another alliance');

# Exercise the invitation routes over the real listener with a linked offline character.
my $invitation_fixture = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1 });
$invitation_fixture->sqlite_busy_timeout(1000);
$invitation_fixture->do('INSERT INTO characters (player_id, name, faction_id, guild_tag) VALUES (?, ?, ?, ?)', undef, $id, 'Invitee', 1, '');
my $invitee = $invitation_fixture->sqlite_last_insert_rowid;
$invitation_fixture->do('INSERT INTO characters (player_id, name) VALUES (?, ?)', undef, $id, 'Other Leader');
my $other_leader = $invitation_fixture->sqlite_last_insert_rowid;
$invitation_fixture->disconnect;
# Administrator linking does not change the current alliance or game session.
my %link_http = (Cookie => $cookie, 'X-Real-IP' => '192.0.2.92');
my $link_fields = { character_id => $logged_in->{character}{id}, vo_character_id => 12345 };
is(request('POST', '/api/admin/character-link', $link_fields, %link_http)->{status}, 403,
    'alliance administrator cannot link a VO ID');
my $link_operator = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1 });
$link_operator->sqlite_busy_timeout(1000);
$link_operator->do('UPDATE player_web_credentials SET is_admin = 1 WHERE player_id = ?', undef, $id);
is(request('POST', '/api/admin/character-link', $link_fields, %link_http)->{status}, 200,
    'global administrator can confirm an existing character link idempotently');
my $link_list = request('GET', '/api/admin/accounts', undef, %link_http)->{body}{result}{characters};
my ($link_record) = grep { $_->{id} == $link_fields->{character_id} } @$link_list;
is_deeply($link_record, { id => $link_fields->{character_id}, player_id => $id, name => 'Pilot', vo_character_id => 12345, retired_at => undef, faction_id => 3, guild_tag => 'FAMY' },
    'confirmed VO ID in administrator list');
is(request('POST', '/api/admin/character-link', { character_id => $invitee, vo_character_id => 12345 }, %link_http)->{status},
    409, 'duplicate VO ID denied');
is(request('POST', '/api/admin/character-link', { %$link_fields, vo_character_id => 12346 }, %link_http)->{status},
    409, 'linked ID cannot be replaced');
$link_operator->do('UPDATE player_web_credentials SET is_admin = 0 WHERE player_id = ?', undef, $id);
$link_operator->disconnect;
is(request('POST', '/api/admin/character-link', { character_id => $invitee, vo_character_id => 12346 }, %link_http)->{status},
    403, 'revocation denies link immediately');
my %invite_http = (Cookie => $cookie, 'X-Real-IP' => '192.0.2.33');
my $creator_id = $logged_in->{character}{id};
my $found = request('POST', '/api/alliance/find-character', { character_id => $creator_id, name => 'Invitee' }, %invite_http);
is_deeply($found->{body}{result}{characters}, [{ id => $invitee, name => 'Invitee', faction_id => 1, guild_tag => '' }], 'real HTTP exact-name lookup');
my $sent_invite = request('POST', '/api/alliance/invite', { character_id => $creator_id, target_character_id => $invitee }, %invite_http);
is($sent_invite->{status}, 201, 'real HTTP invitation sent');
my $sent_id = $sent_invite->{body}{result}{invitation}{id};
my $inbox = request('POST', '/api/alliance/invitations', { character_id => $invitee }, %invite_http);
is_deeply($inbox->{body}{result}{invitations}, [{ id => $sent_id, alliance_id => $created_alliance->{id},
    alliance_name => 'HTTP Alliance', invited_by => 'Pilot', invited_by_faction_id => 3, invited_by_guild_tag => 'FAMY' }], 'real HTTP invitation inbox');
is(request('POST', '/api/alliance/decline', { character_id => $invitee, invitation_id => $sent_id }, %invite_http)->{status},
    200, 'real HTTP decline succeeds');
$sent_invite = request('POST', '/api/alliance/invite', { character_id => $creator_id, target_character_id => $invitee }, %invite_http);
$sent_id = $sent_invite->{body}{result}{invitation}{id};
my $accept = request('POST', '/api/alliance/accept', { character_id => $invitee, invitation_id => $sent_id }, %invite_http);
is($accept->{status}, 200, 'real HTTP acceptance succeeds');
is($accept->{body}{result}{alliance}{role}, 'member', 'accepted character is member');
my $member_status = request('POST', '/api/alliance/status', { character_id => $invitee }, %invite_http);
is($member_status->{body}{result}{alliance}{id}, $created_alliance->{id}, 'member status matches new alliance');
ok(!scalar(grep($_ eq 'invite', @{ $member_status->{body}{result}{alliance}{permissions} })), 'member lacks invite grant');

is_deeply($member_status->{body}{result}{members}, [
    { id => $invitee, name => 'Invitee', role => 'member', faction_id => 1, guild_tag => '' },
    { id => $creator_id, name => 'Pilot', role => 'administrator', faction_id => 3, guild_tag => 'FAMY' },
], 'real HTTP member roster has only safe fields');
my $admin_status = request('POST', '/api/alliance/status', { character_id => $creator_id }, %invite_http);
my ($member_grants) = grep { $_->{id} == $invitee } @{ $admin_status->{body}{result}{members} };
ok(exists $member_grants->{permissions}, 'administrator sees member permissions');
ok(!scalar(grep($_ eq 'invite', @{ $member_grants->{permissions} })), 'invite initially absent from roster');
my $grant_fields = { character_id => $creator_id, target_character_id => $invitee, permission => 'invite' };
is(request('POST', '/api/alliance/permission-grant', $grant_fields, %invite_http)->{status}, 200, 'real HTTP permission granted');
$member_status = request('POST', '/api/alliance/status', { character_id => $invitee }, %invite_http);
ok(scalar(grep($_ eq 'invite', @{ $member_status->{body}{result}{alliance}{permissions} })), 'member sees granted permission');
is(request('POST', '/api/alliance/permission-revoke', $grant_fields, %invite_http)->{status}, 200, 'real HTTP permission revoked');
$member_status = request('POST', '/api/alliance/status', { character_id => $invitee }, %invite_http);
ok(!scalar(grep($_ eq 'invite', @{ $member_status->{body}{result}{alliance}{permissions} })), 'member sees revoked permission');
is(request('POST', '/api/alliance/permission-grant', { %$grant_fields, character_id => $invitee,
    target_character_id => $creator_id }, %invite_http)->{status}, 403, 'real HTTP member cannot grant permission');
is(request('POST', '/api/alliance/leave', { character_id => $creator_id }, %invite_http)->{status},
    409, 'real HTTP administrator cannot leave');
is(request('POST', '/api/alliance/remove', { character_id => $invitee, target_character_id => $creator_id }, %invite_http)->{status},
    403, 'real HTTP regular member cannot remove');
my $second_alliance = request('POST', '/api/alliance/create', { character_id => $other_leader,
    name => 'Other HTTP Alliance' }, %invite_http);
is($second_alliance->{status}, 201, 'second alliance created');
my $cross = request('POST', '/api/alliance/invite', { character_id => $other_leader, target_character_id => $invitee }, %invite_http);
is($cross->{status}, 201, 'real HTTP invitation to allied character succeeds');
my $cross_id = $cross->{body}{result}{invitation}{id};
is(request('POST', '/api/alliance/invitations', { character_id => $invitee }, %invite_http)
    ->{body}{result}{invitations}[0]{id}, $cross_id, 'allied character sees pending invitation');
is(request('POST', '/api/alliance/accept', { character_id => $invitee, invitation_id => $cross_id }, %invite_http)->{status},
    409, 'allied recipient cannot accept yet');
is(request('POST', '/api/alliance/decline', { character_id => $invitee, invitation_id => $cross_id }, %invite_http)->{status},
    200, 'allied recipient may decline via HTTP');
is(request('POST', '/api/alliance/status', { character_id => $invitee }, %invite_http)
    ->{body}{result}{alliance}{id}, $created_alliance->{id}, 'decline leaves membership unchanged');
$cross = request('POST', '/api/alliance/invite', { character_id => $other_leader, target_character_id => $invitee }, %invite_http);
$cross_id = $cross->{body}{result}{invitation}{id};
is(request('POST', '/api/alliance/leave', { character_id => $invitee }, %invite_http)->{status},
    200, 'real HTTP member leaves');
is(request('POST', '/api/alliance/invitations', { character_id => $invitee }, %invite_http)
    ->{body}{result}{invitations}[0]{id}, $cross_id, 'cross-alliance invitation survives leaving');
is(request('POST', '/api/alliance/decline', { character_id => $invitee, invitation_id => $cross_id }, %invite_http)->{status},
    200, 'former member can decline retained invitation');
$sent_invite = request('POST', '/api/alliance/invite', { character_id => $creator_id, target_character_id => $invitee }, %invite_http);
$sent_id = $sent_invite->{body}{result}{invitation}{id};
is(request('POST', '/api/alliance/accept', { character_id => $invitee, invitation_id => $sent_id }, %invite_http)->{status},
    200, 'former member rejoins through HTTP');
is(request('POST', '/api/alliance/remove', { character_id => $creator_id, target_character_id => $invitee }, %invite_http)->{status},
    200, 'real HTTP administrator removes member');
is_deeply(request('POST', '/api/alliance/status', { character_id => $invitee }, %invite_http)->{body}{result},
    { alliance => undef, members => [] }, 'removed character has no alliance or roster');

# Transfer through the real HTTPS account API.
my %transfer_http = (Cookie => $cookie, 'X-Real-IP' => '192.0.2.35');
my $transfer_fields = { character_id => $creator_id, target_character_id => $invitee };
$sent_invite = request('POST', '/api/alliance/invite', $transfer_fields, %transfer_http);
is($sent_invite->{status}, 201, 'invite member for transfer');
is(request('POST', '/api/alliance/accept', { character_id => $invitee,
    invitation_id => $sent_invite->{body}{result}{invitation}{id} }, %transfer_http)->{status},
    200, 'member joins for transfer');
is(request('POST', '/api/alliance/transfer', { character_id => $invitee, target_character_id => $creator_id }, %transfer_http)->{status},
    403, 'regular member cannot transfer');
is(request('POST', '/api/alliance/transfer', { %$transfer_fields, target_character_id => $other_leader }, %transfer_http)->{status},
    404, 'other alliance cannot receive transfer');
my $transfer = request('POST', '/api/alliance/transfer', $transfer_fields, %transfer_http);
is($transfer->{status}, 200, 'real HTTP transfer succeeds');
is_deeply($transfer->{body}{result}, {}, 'transfer returns acknowledgement only');
is(request('POST', '/api/alliance/status', { character_id => $creator_id }, %transfer_http)->{body}{result}{alliance}{role},
    'member', 'former administrator now member');
is(request('POST', '/api/alliance/status', { character_id => $invitee }, %transfer_http)->{body}{result}{alliance}{role},
    'administrator', 'target now administrator');
ok(!$server->active_character($creator_id)->alliance_admin, 'live former administrator updated');
is(request('POST', '/api/alliance/leave', { character_id => $creator_id }, %transfer_http)->{status},
    200, 'former administrator can leave');
is(request('POST', '/api/alliance/leave', { character_id => $invitee }, %transfer_http)->{status},
    409, 'new administrator cannot leave');

my %contribution_http = (Cookie => $cookie, 'X-Real-IP' => '192.0.2.37');
my $temporary = request('POST', '/api/alliance/create', { character_id => $creator_id,
    name => 'Temporary Alliance' }, %contribution_http);
is($temporary->{status}, 201, 'live character creates temporary alliance');
my $temp_id = $temporary->{body}{result}{alliance}{id};
my $sender = { character_id => $creator_id, alliance_id => $temp_id };
my $receiver = { character_id => $invitee, alliance_id => $created_alliance->{id} };
is(request('POST', '/api/alliance/contribution-offer', { %$sender, name => 'HTTP Alliance' }, %contribution_http)->{status},
    200, 'HTTP administrator offers scans');
my $in = request('POST', '/api/alliance/contribution-list', $receiver, %contribution_http)->{body}{result}{offers}[0];
is($in->{direction}, 'incoming', 'HTTP recipient sees incoming offer');
is(request('POST', '/api/alliance/contribution-accept', { %$sender, offer_id => $in->{id} }, %contribution_http)->{status},
    404, 'HTTP sender cannot accept own offer');
is(request('POST', '/api/alliance/disband', { %$sender, disposition => 'discard' }, %contribution_http)->{status},
    409, 'HTTP disband does not discard pending offer');
is(request('POST', '/api/alliance/contribution-accept', { %$receiver, offer_id => $in->{id} }, %contribution_http)->{status},
    200, 'HTTP recipient administrator accepts');
is(request('POST', '/api/alliance/disband', { %$sender, disposition => 'discard' }, %contribution_http)->{status},
    200, 'HTTP sole administrator can disband');
is($server->active_character($creator_id)->alliance_id, undef, 'live character freed from disbanded alliance');
is(request('POST', '/api/alliance/status', { character_id => $creator_id }, %contribution_http)->{body}{result}{alliance},
    undef, 'website sees no alliance');

my %settings_http = (Cookie => $cookie, 'X-Real-IP' => '192.0.2.36');
my $settings = request('POST', '/api/settings/get', { character_id => $invitee }, %settings_http);
is($settings->{status}, 200, 'real HTTP settings read succeeds');
is_deeply($settings->{body}{result}, { character_id => $invitee,
    account => { show_public_chat => 1, show_alliance_chat => 1 },
    character => { show_target_standing => 1 }
}, 'real HTTP settings defaults');
my $setting = { character_id => $invitee, name => 'show_target_standing', value => 0 };
is(request('POST', '/api/settings/set', $setting, %settings_http, Origin => 'https://other.test')->{status},
    403, 'real settings write requires same origin');
is(request('POST', '/api/settings/set', { %$setting, character_id => 99999999 }, %settings_http)->{status},
    404, 'real HTTP rejects inaccessible character');
my $saved_setting = request('POST', '/api/settings/set', $setting, %settings_http);
is($saved_setting->{status}, 200, 'real HTTP settings write succeeds');
is_deeply($saved_setting->{body}{result}, {}, 'real HTTP settings write acknowledges');
is(request('POST', '/api/settings/get', { character_id => $invitee }, %settings_http)->{body}{result}{character}{show_target_standing},
    0, 'real HTTP reads changed preference');

# Recovery must not expose account existence or change game credentials.
my $second_login = request('POST', '/api/account/login', {
    username => 'WebPilot', password => $signup->{web_password},
});
is($second_login->{status}, 200, 'second website session created');
my $second_cookie = $second_login->{cookie};
my $reset_request = { username => 'WebPilot', email => $signup->{email} };
my $unknown = request('POST', '/api/account/password/request', { %$reset_request, username => 'Unknown' });
my $wrong_email = request('POST', '/api/account/password/request', { %$reset_request, email => 'wrong@example.org' });
is($unknown->{status}, 200, 'unknown account gets generic response');
is_deeply($unknown->{body}, $wrong_email->{body}, 'incorrect address gets same response');
my $reset_mail = request('POST', '/api/account/password/request', $reset_request);
is($reset_mail->{status}, 200, 'reset request accepted');
is_deeply($reset_mail->{body}, $unknown->{body}, 'valid and invalid requests have identical JSON');
ok(!defined($reset_mail->{cookie}), 'reset request does not issue session');
my $reset_token = take_email_token($signup->{email}, 'reset');
is(request('POST', '/api/account/password/request', $reset_request)->{status}, 429, 'reset requests rate limited');
my $new_web_password = 'NewWebPass123';
my $reset_fields = { token => $reset_token, web_password => $new_web_password };
is(request('GET', '/api/account/password/reset')->{status}, 405, 'GET does not consume reset token');
is(request('POST', '/api/account/password/reset', $reset_fields, Origin => 'https://elsewhere.test')->{status},
    403, 'cross-origin reset rejected');
is(request('POST', '/api/account/password/reset', { %$reset_fields, token => '0' x 64 })->{status},
    410, 'unknown reset token rejected');
is(request('POST', '/api/account/password/reset', { %$reset_fields, web_password => $signup->{game_password} })->{status},
    409, 'game password cannot become website password');
my $reset = request('POST', '/api/account/password/reset', $reset_fields);
is($reset->{status}, 200, 'website password reset via email');
is_deeply($reset->{body}{result}, {}, 'reset returns no account data');
ok(!defined($reset->{cookie}), 'reset does not log in');
is(request('POST', '/api/account/password/reset', $reset_fields)->{status},
    410, 'reset link single use');
is(request('GET', '/api/account', undef, Cookie => $cookie)->{status}, 401, 'first website session revoked');
is(request('GET', '/api/account', undef, Cookie => $second_cookie)->{status}, 401, 'second website session revoked');
is(request('POST', '/api/account/login', { username => 'WebPilot', password => $signup->{web_password} })->{status},
    401, 'old website password rejected');
my $new_login = request('POST', '/api/account/login', { username => 'WebPilot', password => $new_web_password });
is($new_login->{status}, 200, 'new website password works');
$cookie = $new_login->{cookie};
$signup->{web_password} = $new_web_password;
my $after_reset = request('GET', '/api/account', undef, Cookie => $cookie)->{body}{result};
is($after_reset->{pending_email}, undef, 'pending email change cancelled');
is($after_reset->{email}, $signup->{email}, 'verified email preserved');
is($after_reset->{game_username}, 'GamePilot', 'game username preserved');
is($server->connection_count, 1, 'existing game session remains connected');
my $ping = frame_message({ action => 'system.ping' });
is(syswrite($game, $ping), length($ping), 'game ping still works after reset');
ok(wait_until(sub {
    if ($select->can_read(0)) {
        my $n = sysread($game, my $bytes, 4096);
        BAIL_OUT('Unexpected game disconnect after website password reset') unless $n;
        $input .= $bytes;
    }
    return has_frame($input);
}), 'game still responds');
is_deeply(take_message(\$input), { action => 'system.pong' }, 'game session unaffected by reset');

my $changed = request('POST', '/api/account/game-credentials', {
    web_password => $signup->{web_password}, game_username => 'NewPilot',
    game_password => 'NextTst123',
}, Cookie => $cookie);
is($changed->{status}, 200, 'HTTP credential change successful');
ok(!$server->connection_count, 'game session revoked before HTTP success');
my $replacement = $changed->{cookie};
ok(defined($replacement) && $replacement ne $cookie, 'website cookie rotated');
is(request('GET', '/api/account', undef, Cookie => $cookie)->{status}, 401, 'old website cookie rejected');
is(request('GET', '/api/account', undef, Cookie => $replacement)->{body}{result}{game_username},
    'NewPilot', 'new cookie owns updated account');
my $logout = request('POST', '/api/account/logout', {}, Cookie => $replacement);
is($logout->{status}, 200, 'HTTP logout succeeded');
like($logout->{head}, qr/^set-cookie:.*Max-Age=0\r?$/im, 'logout clears browser cookie');
is(request('GET', '/api/account', undef, Cookie => $replacement)->{status}, 401, 'logged-out token invalid');

close $game;
# Keep one incomplete HTTP transaction open: server shutdown must retire it.
my $stalled = peer($server->web_port);
my $partial = "POST /api/account/login HTTP/1.1\r\nHost: skynet.test\r\nContent-Length: 20\r\n\r\nx";
syswrite($stalled, $partial);
$server->loop->run_once(10);
$server->stop;
ok(!defined($server->web_port), 'HTTP listener stopped');
ok(IO::Select->new($stalled)->can_read(2), 'incomplete HTTP connection closed on shutdown');
close $stalled;

my $plain = Skynet::Server->new(port => 0, database_path => "$dir/plain.sqlite3");
$plain->start;
ok(!defined($plain->web_port), 'web listener disabled by default');
$plain->stop;

done_testing;
