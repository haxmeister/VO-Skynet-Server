package Skynet::Web::HTTP;

use v5.36;
use Carp qw(croak);
use Digest::SHA qw(sha256_hex);
use Socket qw(AF_INET AF_INET6 inet_pton inet_ntop);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use Skynet::Protocol;
use Skynet::Appearance;
use Skynet::Web::Pages;

use constant MAX_BODY => 8192;
use constant MAX_RATE_KEYS => 4096;
use constant COOKIE => '__Host-skynet_session';

# Connect HTTP requests to the private account backend. The listener must
# be restricted to a trusted local HTTPS reverse proxy.
sub new ($class, %option) {
    my $accounts = delete $option{accounts} or croak 'accounts is required';
    my $origin = delete $option{origin};
    my $clock = delete($option{clock}) // sub { clock_gettime(CLOCK_MONOTONIC) };
    croak 'Unknown account HTTP options' if %option;
    croak 'clock must be a code reference' unless ref($clock) eq 'CODE';
    croak 'origin must be an HTTPS origin without a path'
        unless defined($origin) && !ref($origin)
        && $origin =~ /\Ahttps:\/\/([a-z0-9](?:[a-z0-9.-]*[a-z0-9])?(?::[1-9][0-9]{0,4})?)\z/;
    my $host = $1;
    croak 'origin port is out of range' if $host =~ /:([0-9]+)\z/ && $1 > 65535;
    return bless {
        accounts => $accounts, origin => $origin, host => $host,
        clock => $clock, rates => {}, stopped => 0,
    }, $class;
}

# Stop admitting requests or delivering new session cookies during shutdown.
sub stop ($self) { $self->{stopped} = 1; return }

# Security-sensitive headers must occur exactly once.
sub _header ($req, $name) {
    my $values = $req->header_values($name);
    return @$values == 1 ? $values->[0] : undef;
}

# Only trust an explicit address supplied by the local proxy. Count IPv6
# clients by /64 so changing the interface address does not reset a limit.
sub _client_key ($req) {
    my $ip = _header($req, 'x-real-ip');
    return unless defined($ip) && length($ip) <= 45;
    my $v4 = inet_pton(AF_INET, $ip);
    return inet_ntop(AF_INET, $v4) if defined($v4);
    my $v6 = inet_pton(AF_INET6, $ip);
    return unless defined $v6;
    return inet_ntop(AF_INET, substr($v6, 12, 4))
        if substr($v6, 0, 12) eq ("\0" x 10 . "\xff\xff");
    return inet_ntop(AF_INET6, substr($v6, 0, 8) . ("\0" x 8)) . '/64';
}

# Atomically check fixed-window limits before charging an admitted request.
# Never evict a live limit to make room for a new attacker-controlled key.
sub _allow ($self, @rules) {
    my $now = $self->{clock}->();
    my $rates = $self->{rates};
    my $needed = 0;
    for my $rule (@rules) {
        my ($key, $limit, $window) = @$rule;
        my $entry = $rates->{$key};
        if ($entry && $now >= $entry->{until}) {
            delete $rates->{$key};
            $entry = undef;
        }
        return 0 if $entry && $entry->{count} >= $limit;
        ++$needed unless $entry;
    }
    if (keys(%$rates) + $needed > MAX_RATE_KEYS) {
        delete $rates->{$_} for grep { $now >= $rates->{$_}{until} } keys %$rates;
        return 0 if keys(%$rates) + $needed > MAX_RATE_KEYS;
    }
    for my $rule (@rules) {
        my ($key, $limit, $window) = @$rule;
        my $entry = $rates->{$key} //= { count => 0, until => $now + $window };
        ++$entry->{count};
    }
    return 1;
}

# Read only our session cookie. Reject duplicate or malformed session cookies
# instead of guessing which value a browser meant to use.
sub _cookie ($req) {
    my $values = $req->header_values('cookie');
    return (0, undef) if @$values > 1;
    return (1, undef) unless @$values;
    my @tokens;
    for my $pair (split /;/, $values->[0]) {
        $pair =~ s/\A[ \t]+|[ \t]+\z//g;
        my ($name, $value) = split /=/, $pair, 2;
        push @tokens, $value if defined($name) && $name eq COOKIE;
    }
    return (1, undef) unless @tokens;
    return (0, undef) unless @tokens == 1 && defined($tokens[0])
        && $tokens[0] =~ /\A[0-9a-f]{64}\z/;
    return (1, $tokens[0]);
}

# The __Host- prefix requires Secure, Path=/ and no Domain attribute.
sub _set_cookie ($token = undef) {
    return COOKIE . '=' . ($token // '')
        . '; Path=/; Secure; HttpOnly; SameSite=Strict'
        . (defined($token) ? '' : '; Max-Age=0');
}

# Common security headers for both static pages and JSON replies.
sub _send ($tx, $status, $type, $body, $csp, @headers) {
    return 0 if $tx->is_terminal;
    return !!eval {
        $tx->respond(status => $status, headers => [
            ['Content-Type', $type],
            ['Cache-Control', 'no-store'],
            ['X-Content-Type-Options', 'nosniff'],
            ['Referrer-Policy', 'no-referrer'],
            ['Content-Security-Policy', $csp],
            @headers,
        ], body => $body);
        1;
    };
}

# Respond with safe JSON only. Do not echo raw backend replies, tokens,
# passwords, request paths or exception messages.
sub _respond ($tx, $status, $body, @headers) {
    return 0 if $tx->is_terminal;
    my $json = eval { Skynet::Protocol::encode($body) };
    return 0 unless defined $json;
    return _send($tx, $status, 'application/json; charset=utf-8',
        $json,
        "default-src 'none'; frame-ancestors 'none'", @headers);
}

# The page is static. Only fixed, same-origin script, style and API requests
# are permitted. Native form submission is blocked even if JS fails to load.
sub _page ($tx, $req, $asset) {
    return _error($tx, 405, 'Method not allowed', ['Allow', 'GET'])
        unless $req->method eq 'GET';
    return _error($tx, 400, 'Unexpected request body') if length($req->body // '');
    return _send($tx, 200, @$asset,
        "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; form-action 'none'; base-uri 'none'; frame-ancestors 'none'");
}

sub _error ($tx, $status, $message, @headers) {
    return _respond($tx, $status, { ok => 0, error => $message }, @headers);
}

sub _limited ($tx, $seconds = 60) {
    return _error($tx, 429, 'Too many requests; try again later', ['Retry-After', "$seconds"]);
}

# Map expected backend failures without leaking worker or SQL errors.
sub _failure ($tx, $action, $reply) {
    my $error = $reply->{error} // '';
    if ($error eq 'Website login required' || $error eq 'Website account not found') {
        return _error($tx, 401, 'Website login required');
    }
    if ($error =~ /\A(?:Database |Server unavailable|Website session unavailable|Credential change already pending|Mail service unavailable)/) {
        return _error($tx, 503, 'Service unavailable; check account details before retrying a change');
    }
    if ($action =~ /\Aadmin_/) {
        return _error($tx, 403, 'Skynet administrator required')
            if $error eq 'Skynet administrator required';
        return _error($tx, 400, $error)
            if $error eq 'Invalid character ID' || $error eq 'Invalid VO character ID';
        return _error($tx, 404, $error) if $error eq 'Character not found';
        return _error($tx, 409, $error)
            if $error eq 'Character already linked to a different VO ID' || $error eq 'VO character ID already linked'
            || $error eq 'Transfer alliance administration before removal'
            || $error eq 'Membership change pending';
        return _error($tx, 503, 'Administration request could not be confirmed');
    }
    if ($action eq 'settings_get' || $action eq 'settings_set') {
        return _error($tx, 404, 'Character not found on this account')
            if $error eq 'Character not found on this account';
        return _error($tx, 400, $error)
            if $error eq 'Invalid character ID' || $error eq 'Unknown setting for this scope'
            || $error eq 'Setting value must be 0 or 1';
        return _error($tx, 503, 'Settings request could not be confirmed; refresh before retrying');
    }
    if ($action eq 'create_alliance' || $action =~ /\Aalliance_/) {
        return _error($tx, 404, 'Character not found on this account')
            if $error eq 'Character not found' || $error eq 'Character not found on this account';
        return _error($tx, 404, $error)
            if $error eq 'Invitation not found' || $error eq 'Target character not found'
            || $error eq 'Target is not a member of this alliance'
            || $error eq 'Target alliance not found' || $error eq 'Contribution offer not found';
        return _error($tx, 403, $error)
            if $error eq 'Alliance invitation permission required' || $error eq 'Alliance administrator required';
        return _error($tx, 409, $error)
            if $error eq 'Alliance name already in use'
            || $error eq 'Character already belongs to an alliance'
            || $error eq 'Membership change pending'
            || $error eq 'Target already belongs to this alliance' || $error eq 'Invitation already exists'
            || $error eq 'Character is not in an alliance' || $error eq 'Cannot remove the administrator'
            || $error eq 'Administrator cannot leave until administration is transferred'
            || $error eq 'Administrator permissions are implicit'
            || $error eq 'Cannot transfer administration to yourself'
            || $error eq 'Alliance membership changed; refresh'
            || $error eq 'Cannot contribute to your own alliance'
            || $error eq 'Contribution offer already pending'
            || $error eq 'Transfer administration before disbanding'
            || $error eq 'Resolve pending contribution offers before disbanding';
        return _error($tx, 400, $error)
            if $error eq 'Invalid character ID'
            || $error eq 'Alliance name must be nonblank and at most 64 characters'
            || $error eq 'Character name required'
            || $error eq 'Invalid target_character_id' || $error eq 'Invalid invitation_id'
            || $error eq 'Invalid permission' || $error eq 'Unknown alliance permission'
            || $error eq 'Invalid alliance_id' || $error eq 'Invalid offer_id'
            || $error eq 'Invalid disband disposition';
        return _error($tx, 503, 'Alliance request could not be confirmed; refresh before retrying');
    }
    return _error($tx, 401, 'Invalid username or password') if $action eq 'login';
    return _error($tx, 403, 'Website authentication failed') if $error eq 'Website authentication failed';
    return _error($tx, 400, 'Invalid or expired verification link') if $action eq 'verify_email';
    if ($action eq 'reset_password') {
        return _error($tx, 410, 'Invalid or expired password reset link')
            if $error eq 'Invalid or expired password reset link';
        return _error($tx, 409, 'Choose a password different from your old website and game passwords')
            if $error eq 'Choose a different website password';
        return _error($tx, 400, 'New passwords must contain 10-256 characters');
    }
    return _error($tx, 400, 'Invalid email address') if $error eq 'Invalid email address';
    return _error($tx, 409, 'Unable to use those account credentials')
        if $error =~ /(?:already in use|already exist|could not be changed)/;
    return _error($tx, 400, 'Use valid usernames and different passwords of 10-256 characters');
}

# Deliver a newly-issued token only through Set-Cookie. Revoke it if the
# transaction was abandoned or fails during response delivery.
sub _complete ($self, $tx, $action, $old_token, $reply) {
    my $accounts = $self->{accounts};
    my $new_token = $reply->{session_token};
    if ($self->{stopped} || $tx->is_terminal) {
        $accounts->logout($new_token) if defined $new_token;
        return;
    }
    return _failure($tx, $action, $reply) unless $reply->{ok};

    my @headers;
    if ($action eq 'login' || $action eq 'change') {
        # Login creates a fresh session; end the previous browser session.
        $accounts->logout($old_token) if defined $old_token;
        push @headers, ['Set-Cookie', _set_cookie($new_token)];
        if (defined $new_token) {
            my $registered = eval {
                $tx->on_finish(sub ($finished) {
                    $accounts->logout($new_token) unless $finished->is_complete;
                });
                1;
            };
            unless ($registered) {
                $accounts->logout($new_token);
                return _error($tx, 503, 'Website session unavailable');
            }
        }
    }
    my $result = $reply->{result};
    my %safe;
    if ($action eq 'details') {
        @safe{qw(player_id web_username game_username email pending_email)} = @$result{qw(player_id web_username game_username email pending_email)};
        $safe{is_admin} = $result->{is_admin} ? 1 : 0;
    }
    elsif ($action eq 'admin_accounts') {
        $safe{accounts} = [map {
            my $account = $_;
            +{ map { $_ => $account->{$_} } qw(player_id web_username game_username is_admin) }
        } @{ $result->{accounts} }];
        $safe{characters} = [map {
            my $character = $_;
            +{ (map { $_ => $character->{$_} } qw(id player_id name vo_character_id retired_at)),
                Skynet::Appearance::fields($character) }
        } @{ $result->{characters} }];
    }
    elsif ($action =~ /\Aadmin_(?:link|remove)_character\z/) {
        # Acknowledgement only; the browser reloads the list.
    }
    elsif ($action eq 'characters') {
        $safe{characters} = [map {
            my $character = $_;
            +{ (map { $_ => $character->{$_} } qw(id name alliance_id alliance_name alliance_role)),
                (defined($character->{vo_character_id}) ? (vo_character_id => 0 + $character->{vo_character_id}) : ()),
                Skynet::Appearance::fields($character) }
        } @{ $result->{characters} }];
    }
    elsif ($action eq 'settings_get') {
        @safe{qw(character_id account character)} = @$result{qw(character_id account character)};
    }
    elsif ($action eq 'settings_set') {
        # Acknowledgement only.
    }
    elsif ($action eq 'create_alliance' || $action eq 'alliance_accept' || $action eq 'alliance_status') {
        my $alliance = $result->{alliance};
        $safe{alliance} = $alliance ? { map { $_ => $alliance->{$_} } qw(id name admin_character_id role) } : undef;
        if ($action eq 'alliance_status') {
            $safe{alliance}{permissions} = $alliance->{permissions} if $alliance;
            # Only the administrator needs other members' individual grants.
            # The current member's effective permissions are in alliance.permissions.
            my $admin = $alliance && $alliance->{role} eq 'administrator';
            my %supported = $admin ? map { $_ => 1 } @{ $alliance->{permissions} } : ();
            $safe{members} = [map {
                my $member = $_;
                my %entry = (id => $member->{id}, name => $member->{name}, role => $member->{role},
                    Skynet::Appearance::fields($member));
                $entry{permissions} = [grep { $supported{$_} } @{ $member->{permissions} // [] }] if $admin;
                \%entry;
            } @{ $result->{members} // [] }];
        }
    }
    elsif ($action eq 'alliance_find_character') {
        $safe{characters} = [map { +{ id => $_->{id}, name => $_->{name}, Skynet::Appearance::fields($_) } } @{ $result->{characters} }];
    }
    elsif ($action eq 'alliance_invitations') {
        $safe{invitations} = [map {
            my $invitation = $_;
            +{ (map { $_ => $invitation->{$_} } qw(id alliance_id alliance_name invited_by)),
                Skynet::Appearance::fields($invitation, 'invited_by_') }
        } @{ $result->{invitations} }];
    }
    elsif ($action eq 'alliance_invite') {
        my $invitation = $result->{invitation};
        $safe{invitation} = { map { $_ => $invitation->{$_} } qw(id alliance_id character_id) };
    }
    elsif ($action eq 'alliance_contribution_list') {
        $safe{offers} = [map {
            my $offer = $_;
            +{ map { $_ => $offer->{$_} } qw(id state copied source_name target_name direction) }
        } @{ $result->{offers} }];
    }
    elsif ($action eq 'alliance_disband' || $action eq 'alliance_contribute_public'
        || $action eq 'alliance_contribution_accept') {
        $safe{copied} = 0 + $result->{copied};
    }
    elsif ($action =~ /\Aalliance_contribution_(?:offer|decline|cancel)\z/) {
        # Acknowledgement only.
    }
    elsif ($action eq 'alliance_decline' || $action eq 'alliance_leave' || $action eq 'alliance_remove' || $action eq 'alliance_transfer'
        || $action eq 'alliance_permission_grant' || $action eq 'alliance_permission_revoke') {
        # Acknowledgement only.
    }
    elsif ($action eq 'change') {
        @safe{qw(player_id game_username)} = @$result{qw(player_id username)};
    }
    elsif ($action eq 'request_email') {
        $safe{verification_queued} = $result->{verification_queued} ? 1 : 0;
    }
    elsif ($action eq 'verify_email' || $action eq 'request_password_reset' || $action eq 'reset_password') {
        # Token operations never return account data or a session.
    }
    else {
        @safe{qw(player_id web_username)} = @$result{qw(player_id username)};
        $safe{verification_queued} = $result->{verification_queued} ? 1 : 0
            if $action eq 'register' && exists $result->{verification_queued};
    }
    my $sent = _respond($tx, ($action eq 'register' || $action eq 'create_alliance' || $action eq 'alliance_invite') ? 201 : 200, { ok => 1, result => \%safe }, @headers);
    $accounts->logout($new_token) if !$sent && defined $new_token;
    return;
}

# Process the exact API paths; no query-string credentials or CORS support.
sub handle ($self, $tx, $req) {
    return _error($tx, 503, 'Service unavailable') if $self->{stopped};
    my $host = _header($req, 'host');
    my $proto = _header($req, 'x-forwarded-proto');
    my $ip = _client_key($req);
    return _error($tx, 403, 'Untrusted proxy request')
        unless defined($host) && lc($host) eq $self->{host}
        && defined($proto) && $proto eq 'https' && defined($ip);

    if (my $asset = Skynet::Web::Pages::asset($req->target)) {
        return _page($tx, $req, $asset);
    }

    my %routes = (
        '/api/account' => ['GET', 'details'],
        '/api/account/characters' => ['GET', 'characters'],
        '/api/admin/accounts' => ['GET', 'admin_accounts'],
        '/api/admin/character-link' => ['POST', 'admin_link_character'],
        '/api/admin/character-remove' => ['POST', 'admin_remove_character'],
        '/api/settings/get' => ['POST', 'settings_get'],
        '/api/settings/set' => ['POST', 'settings_set'],
        '/api/alliance/create' => ['POST', 'create_alliance'],
        '/api/alliance/status' => ['POST', 'alliance_status'],
        '/api/alliance/find-character' => ['POST', 'alliance_find_character'],
        '/api/alliance/invite' => ['POST', 'alliance_invite'],
        '/api/alliance/invitations' => ['POST', 'alliance_invitations'],
        '/api/alliance/accept' => ['POST', 'alliance_accept'],
        '/api/alliance/decline' => ['POST', 'alliance_decline'],
        '/api/alliance/leave' => ['POST', 'alliance_leave'],
        '/api/alliance/remove' => ['POST', 'alliance_remove'],
        '/api/alliance/transfer' => ['POST', 'alliance_transfer'],
        '/api/alliance/disband' => ['POST', 'alliance_disband'],
        '/api/alliance/contribute-public' => ['POST', 'alliance_contribute_public'],
        '/api/alliance/contribution-list' => ['POST', 'alliance_contribution_list'],
        '/api/alliance/contribution-offer' => ['POST', 'alliance_contribution_offer'],
        '/api/alliance/contribution-accept' => ['POST', 'alliance_contribution_accept'],
        '/api/alliance/contribution-decline' => ['POST', 'alliance_contribution_decline'],
        '/api/alliance/contribution-cancel' => ['POST', 'alliance_contribution_cancel'],
        '/api/alliance/permission-grant' => ['POST', 'alliance_permission_grant'],
        '/api/alliance/permission-revoke' => ['POST', 'alliance_permission_revoke'],
        '/api/account/register' => ['POST', 'register'],
        '/api/account/login' => ['POST', 'login'],
        '/api/account/game-credentials' => ['POST', 'change'],
        '/api/account/email' => ['POST', 'request_email'],
        '/api/account/email/verify' => ['POST', 'verify_email'],
        '/api/account/password/request' => ['POST', 'request_password_reset'],
        '/api/account/password/reset' => ['POST', 'reset_password'],
        '/api/account/logout' => ['POST', 'logout'],
    );
    my $route = $routes{$req->target} or return _error($tx, 404, 'Not found');
    my ($method, $action) = @$route;
    return _error($tx, 405, 'Method not allowed', ['Allow', $method]) unless $req->method eq $method;

    # Same-origin JSON plus a custom header prevents cross-site form posts
    # and browser fetches, including login and signup CSRF. No CORS headers.
    my $origin = _header($req, 'origin');
    if ($method eq 'POST') {
        return _error($tx, 403, 'Same-origin request required')
            unless defined($origin) && $origin eq $self->{origin}
            && (_header($req, 'x-skynet-csrf') // '') eq '1';
    }
    elsif (@{ $req->header_values('origin') } && (!defined($origin) || $origin ne $self->{origin})) {
        return _error($tx, 403, 'Same-origin request required');
    }
    return _limited($tx) unless $self->_allow(
        ['all', 240, 60], ["ip:$ip", 60, 60],
    );

    my ($valid_cookie, $token) = _cookie($req);
    return _error($tx, 400, 'Invalid session cookie') unless $valid_cookie;
    my $body = $req->body // '';
    return _error($tx, 413, 'Request body too large') if length($body) > MAX_BODY;
    my $fields;
    if ($method eq 'POST') {
        my $type = _header($req, 'content-type');
        return _error($tx, 415, 'JSON request required')
            unless defined($type) && $type =~ /\Aapplication\/json(?:;\s*charset=utf-8)?\z/i
            && !@{ $req->header_values('content-encoding') };
        $fields = eval { Skynet::Protocol::decode($body) };
        return _error($tx, 400, 'Invalid JSON object') unless $fields;
        my %allowed = map { $_ => 1 } $action eq 'register'
            ? qw(web_username web_password game_username game_password email)
            : $action eq 'login' ? qw(username password)
            : $action eq 'admin_link_character' ? qw(character_id vo_character_id)
            : $action eq 'admin_remove_character' ? qw(character_id)
            : $action eq 'settings_get' ? qw(character_id)
            : $action eq 'settings_set' ? qw(character_id name value)
            : ($action eq 'create_alliance' || $action eq 'alliance_find_character') ? qw(character_id name)
            : ($action eq 'alliance_status' || $action eq 'alliance_invitations' || $action eq 'alliance_leave') ? qw(character_id)
            : ($action eq 'alliance_invite' || $action eq 'alliance_remove' || $action eq 'alliance_transfer') ? qw(character_id target_character_id)
            : ($action eq 'alliance_accept' || $action eq 'alliance_decline') ? qw(character_id invitation_id)
            : ($action eq 'alliance_permission_grant' || $action eq 'alliance_permission_revoke') ? qw(character_id target_character_id permission)
            : $action eq 'alliance_disband' ? qw(character_id alliance_id disposition)
            : ($action eq 'alliance_contribute_public' || $action eq 'alliance_contribution_list') ? qw(character_id alliance_id)
            : $action eq 'alliance_contribution_offer' ? qw(character_id alliance_id name)
            : $action =~ /\Aalliance_contribution_(?:accept|decline|cancel)\z/ ? qw(character_id alliance_id offer_id)
            : $action eq 'change' ? qw(web_password game_username game_password)
            : $action eq 'request_email' ? qw(email web_password)
            : $action eq 'verify_email' ? qw(token)
            : $action eq 'request_password_reset' ? qw(username email)
            : $action eq 'reset_password' ? qw(token web_password) : ();
        return _error($tx, 400, 'Unexpected account field') if grep { !$allowed{$_} } keys %$fields;
    }
    else {
        return _error($tx, 400, 'Unexpected request body') if length $body;
    }

    my $accounts = $self->{accounts};
    if ($action eq 'logout') {
        $accounts->logout($token);
        return _respond($tx, 200, { ok => 1 }, ['Set-Cookie', _set_cookie()]);
    }
    if ($action eq 'details' || $action eq 'characters' || $action =~ /\Aadmin_/ || $action eq 'create_alliance' || $action =~ /\A(?:alliance|settings)_/ || $action eq 'change' || $action eq 'request_email') {
        return _error($tx, 401, 'Website login required') unless defined $token;
    }

    # Limit expensive operations separately from general API requests.
    my @auth_rules;
    if ($action eq 'login') {
        my $name = $fields->{username};
        $name = defined($name) && !ref($name) && $name =~ /\A[A-Za-z0-9_]{3,32}\z/ ? lc($name) : 'invalid';
        @auth_rules = (["login-ip:$ip", 10, 60], ["login-name:$name", 8, 60]);
    }
    elsif ($action eq 'register') {
        @auth_rules = (["signup-ip:$ip", 3, 600]);
    }
    elsif ($action eq 'change') {
        @auth_rules = (["change-ip:$ip", 5, 60], ['change-session:' . sha256_hex($token), 5, 60]);
    }
    elsif ($action eq 'request_email') {
        @auth_rules = (["email-ip:$ip", 3, 600], ['email-session:' . sha256_hex($token), 3, 600]);
    }
    elsif ($action eq 'request_password_reset') {
        my $name = $fields->{username};
        $name = defined($name) && !ref($name) && $name =~ /\A[A-Za-z0-9_]{3,32}\z/ ? lc($name) : 'invalid';
        @auth_rules = (["reset-request-ip:$ip", 3, 600], ["reset-request-name:$name", 3, 600]);
    }
    elsif ($action eq 'reset_password') {
        @auth_rules = (["reset-ip:$ip", 5, 60]);
    }
    return _limited($tx, ($action eq 'register' || $action eq 'request_email' || $action eq 'request_password_reset') ? 600 : 60)
        if @auth_rules && !$self->_allow(['auth', 40, 60], @auth_rules);

    # The worker returns asynchronously. Hold the transaction until completion;
    # _complete checks whether the connection still exists.
    my $cb = sub ($reply) { $self->_complete($tx, $action, $token, $reply) };
    if ($action eq 'details') {
        $accounts->details($token, $cb);
    }
    elsif ($action eq 'characters') {
        $accounts->characters($token, $cb);
    }
    elsif ($action eq 'admin_accounts') {
        $accounts->admin_accounts($token, $cb);
    }
    elsif ($action =~ /\Aadmin_(?:link|remove)_character\z/) {
        $accounts->$action($token, $fields, $cb);
    }
    elsif ($action eq 'settings_get' || $action eq 'settings_set') {
        $accounts->$action($token, $fields, $cb);
    }
    elsif ($action eq 'create_alliance') {
        $accounts->create_alliance($token, $fields, $cb);
    }
    elsif ($action eq 'alliance_status' || $action eq 'alliance_find_character'
        || $action eq 'alliance_invite' || $action eq 'alliance_invitations'
        || $action eq 'alliance_accept' || $action eq 'alliance_decline'
        || $action eq 'alliance_leave' || $action eq 'alliance_remove' || $action eq 'alliance_transfer'
        || $action eq 'alliance_permission_grant' || $action eq 'alliance_permission_revoke'
        || $action eq 'alliance_disband' || $action eq 'alliance_contribute_public'
        || $action =~ /\Aalliance_contribution_(?:list|offer|accept|decline|cancel)\z/) {
        $accounts->$action($token, $fields, $cb);
    }
    elsif ($action eq 'change') {
        $accounts->change_game_credentials($token, $fields, $cb);
    }
    elsif ($action eq 'request_email') {
        $accounts->request_email($token, $fields, $cb);
    }
    elsif ($action eq 'verify_email') {
        $accounts->verify_email($fields, $cb);
    }
    elsif ($action eq 'request_password_reset') {
        $accounts->request_password_reset($fields, $cb);
    }
    elsif ($action eq 'reset_password') {
        $accounts->reset_password($fields, $cb);
    }
    elsif ($action eq 'login') {
        $accounts->login($fields, $cb);
    }
    else {
        $accounts->register($fields, $cb);
    }
    return;
}

1;
