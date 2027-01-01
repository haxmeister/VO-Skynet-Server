use v5.36;
use Test::More;
use Skynet::Protocol;
use Skynet::Web::HTTP;

# Use the public request/transaction method shapes without loading the
# native HTTP stack. The integration test exercises the real listener.
{
    package Local::Request;
    sub new ($class, %args) { bless \%args, $class }
    sub method ($self) { $self->{method} }
    sub target ($self) { $self->{target} }
    sub body ($self) { $self->{body} }
    sub header_values ($self, $name) {
        return [map { $_->[1] } grep { lc($_->[0]) eq lc($name) } @{ $self->{headers} }];
    }
}
{
    package Local::Transaction;
    sub new ($class) { bless {}, $class }
    sub is_terminal ($self) { !!$self->{terminal} }
    sub is_complete ($self) { !!$self->{complete} }
    sub on_finish ($self, $cb) { $self->{finish} = $cb }
    sub respond ($self, %reply) {
        $self->{reply} = \%reply;
        $self->{terminal} = $self->{complete} = 1;
        $self->{finish}->($self) if $self->{finish};
    }
    sub disconnect ($self) {
        $self->{terminal} = 1;
        $self->{finish}->($self) if $self->{finish};
    }
}
{
    package Local::Accounts;
    sub new ($class) { bless { calls => [], logouts => [] }, $class }
    sub register ($self, $params, $cb) {
        push @{ $self->{calls} }, ['register', $params];
        $cb->({ ok => 1, result => { player_id => 7, username => $params->{web_username} } });
    }
    sub login ($self, $params, $cb) {
        push @{ $self->{calls} }, ['login', $params];
        if ($self->{delay}) { $self->{pending} = $cb; return }
        $cb->({ ok => 1, result => { player_id => 7, username => 'Owner' },
            session_token => 'a' x 64 });
    }
    sub details ($self, $token, $cb) {
        push @{ $self->{calls} }, ['details', $token];
        $cb->({ ok => 1, result => { player_id => 7, web_username => 'Owner', game_username => 'Pilot' } });
    }
    sub admin_accounts ($self, $token, $cb) {
        push @{ $self->{calls} }, ['admin_accounts', $token];
        return $cb->({ ok => 0, error => 'Skynet administrator required' })
            unless $self->{global_admin};
        $cb->({ ok => 1, result => { accounts => [
            { player_id => 7, web_username => 'Owner', game_username => 'Pilot',
                is_admin => 1, password_hash => 'never return this', email => 'private@example.test' }
        ], characters => [
            { id => 11, player_id => 7, name => 'Pilot', vo_character_id => undef, retired_at => undef, faction_id => 3, guild_tag => 'FAMY', private => 'secret' }
        ] } });
    }
    sub admin_link_character ($self, $token, $params, $cb) {
        push @{ $self->{calls} }, ['admin_link_character', $token, $params];
        return $cb->({ ok => 0, error => 'Skynet administrator required' }) unless $self->{global_admin};
        return $cb->({ ok => 0, error => 'VO character ID already linked' }) if $params->{vo_character_id} == 9;
        $cb->({ ok => 1, result => { private => 'secret' } });
    }
    sub admin_remove_character ($self, $token, $params, $cb) {
        push @{ $self->{calls} }, ['admin_remove_character', $token, $params];
        return $cb->({ ok => 0, error => 'Skynet administrator required' }) unless $self->{global_admin};
        return $cb->({ ok => 0, error => 'Transfer alliance administration before removal' }) if $params->{character_id} == 99;
        $cb->({ ok => 1, result => { private => 'secret' } });
    }
    sub characters ($self, $token, $cb) {
        push @{ $self->{calls} }, ['characters', $token];
        $cb->({ ok => 1, result => { characters => [
            { id => 11, name => 'Pilot', vo_character_id => 12345, alliance_id => 5, alliance_name => 'ITO',
              alliance_role => 'administrator', faction_id => 3, guild_tag => 'FAMY', player_id => 7, password_hash => 'secret' },
            { id => 12, name => 'Trader', alliance_id => undef, alliance_name => undef,
              alliance_role => undef, faction_id => 4, guild_tag => '[invalid]' },
        ] } });
    }
    sub settings_get ($self, $token, $params, $cb) {
        push @{ $self->{calls} }, ['settings_get', $token, $params];
        return $cb->({ ok => 0, error => 'Character not found on this account' }) if ($params->{character_id} // 0) == 99;
        $cb->({ ok => 1, result => { character_id => $params->{character_id},
            account => { show_public_chat => 1, show_alliance_chat => 1 },
            character => $params->{character_id} ? { show_target_standing => 1 } : undef,
            private => 'secret' } });
    }
    sub settings_set ($self, $token, $params, $cb) {
        push @{ $self->{calls} }, ['settings_set', $token, $params];
        return $cb->({ ok => 0, error => 'Unknown setting for this scope' }) if $params->{name} eq 'password';
        return $cb->({ ok => 0, error => 'Setting value must be 0 or 1' }) if $params->{value} == 2;
        $cb->({ ok => 1, result => { private => 'secret' } });
    }
    sub create_alliance ($self, $token, $params, $cb) {
        push @{ $self->{calls} }, ['create_alliance', $token, $params];
        return $cb->({ ok => 0, error => 'Character not found on this account' }) if $params->{character_id} == 99;
        return $cb->({ ok => 0, error => 'Alliance name already in use' }) if $params->{name} eq 'Taken';
        return $cb->({ ok => 0, error => 'Character already belongs to an alliance' }) if $params->{character_id} == 11;
        return $cb->({ ok => 0, error => 'Database request timed out' }) if $params->{name} eq 'Timeout';
        $cb->({ ok => 1, result => { alliance => { id => 6, name => $params->{name},
            admin_character_id => 12, role => 'administrator', private => 'secret' }, members => ['private'] } });
    }
    sub alliance_status ($self, $token, $params, $cb) {
        $cb->({ ok => 1, result => { alliance => { id => 5, name => 'ITO', role => $params->{character_id} == 11 ? 'administrator' : 'member',
            admin_character_id => 11, permissions => $params->{character_id} == 11 ? ['invite'] : [], private => 'secret' }, members => [
            { id => 11, name => 'Pilot', role => 'administrator', faction_id => 3, guild_tag => 'FAMY', player_id => 7, permissions => ['invite'] },
            { id => 12, name => 'Trader', role => 'member', faction_id => 1, guild_tag => '', permissions => ['secret'] },
        ] } });
    }
    sub alliance_find_character ($self, $token, $params, $cb) {
        $cb->({ ok => 1, result => { characters => [{ id => 12, name => 'Trader', faction_id => 1, guild_tag => '', player_id => 8 }] } });
    }
    sub alliance_invite ($self, $token, $params, $cb) {
        return $cb->({ ok => 0, error => 'Alliance invitation permission required' }) if $params->{character_id} == 12;
        return $cb->({ ok => 0, error => 'Target already belongs to this alliance' }) if $params->{target_character_id} == 11;
        $cb->({ ok => 1, result => { invitation => { id => 17, alliance_id => 5, character_id => 12, private => 'secret' } } });
    }
    sub alliance_invitations ($self, $token, $params, $cb) {
        $cb->({ ok => 1, result => { invitations => [{ id => 17, alliance_id => 5, alliance_name => 'ITO',
            invited_by => 'Pilot', invited_by_faction_id => 3, invited_by_guild_tag => 'FAMY', player_id => 99 }] } });
    }
    sub alliance_accept ($self, $token, $params, $cb) {
        $cb->({ ok => 1, result => { alliance => { id => 5, name => 'ITO', role => 'member', admin_character_id => 11 } } });
    }
    sub alliance_decline ($self, $token, $params, $cb) {
        return $cb->({ ok => 0, error => 'Invitation not found' }) if $params->{invitation_id} == 99;
        $cb->({ ok => 1, result => { private => 'secret' } });
    }
    sub alliance_leave ($self, $token, $params, $cb) {
        return $cb->({ ok => 0, error => 'Administrator cannot leave until administration is transferred' })
            if $params->{character_id} == 11;
        $cb->({ ok => 1, result => { alliance => undef, members => [] } });
    }
    sub alliance_remove ($self, $token, $params, $cb) {
        return $cb->({ ok => 0, error => 'Alliance administrator required' }) if $params->{character_id} != 11;
        return $cb->({ ok => 0, error => 'Cannot remove the administrator' }) if $params->{target_character_id} == 11;
        return $cb->({ ok => 0, error => 'Target is not a member of this alliance' }) if $params->{target_character_id} == 99;
        $cb->({ ok => 1, result => { alliance => { private => 'secret' }, members => [] } });
    }
    sub alliance_transfer ($self, $token, $params, $cb) {
        return $cb->({ ok => 0, error => 'Alliance administrator required' }) if $params->{character_id} != 11;
        return $cb->({ ok => 0, error => 'Cannot transfer administration to yourself' }) if $params->{target_character_id} == 11;
        return $cb->({ ok => 0, error => 'Target is not a member of this alliance' }) if $params->{target_character_id} == 99;
        $cb->({ ok => 1, result => { alliance => { private => 'secret' }, members => [] } });
    }
    sub alliance_contribution_list ($self, $token, $params, $cb) {
        $cb->({ ok => 1, result => { offers => [{ id => 7, state => 'pending', copied => 0,
            source_name => 'ITO', target_name => 'Traders', direction => 'outgoing', player_id => 99 }] } });
    }
    sub alliance_contribution_offer ($self, $token, $params, $cb) {
        $cb->({ ok => 1, result => { private => 'secret' } });
    }
    sub alliance_contribution_accept ($self, $token, $params, $cb) {
        return $cb->({ ok => 0, error => 'Contribution offer not found' }) if $params->{offer_id} == 99;
        $cb->({ ok => 1, result => { copied => 5, private => 'secret' } });
    }
    sub alliance_contribution_decline ($self, $token, $params, $cb) {
        $cb->({ ok => 1, result => { private => 'secret' } });
    }
    sub alliance_contribution_cancel ($self, $token, $params, $cb) {
        $cb->({ ok => 1, result => { private => 'secret' } });
    }
    sub alliance_contribute_public ($self, $token, $params, $cb) {
        return $cb->({ ok => 0, error => 'Alliance administrator required' }) if $params->{character_id} == 12;
        $cb->({ ok => 1, result => { copied => 5, private => 'secret' } });
    }
    sub alliance_disband ($self, $token, $params, $cb) {
        return $cb->({ ok => 0, error => 'Resolve pending contribution offers before disbanding' }) if $params->{alliance_id} == 99;
        return $cb->({ ok => 0, error => 'Invalid disband disposition' }) if $params->{disposition} ne 'public';
        $cb->({ ok => 1, result => { copied => 5, private => 'secret' } });
    }
    sub alliance_permission_grant ($self, $token, $params, $cb) {
        return $cb->({ ok => 0, error => 'Alliance administrator required' }) if $params->{character_id} != 11;
        return $cb->({ ok => 0, error => 'Administrator permissions are implicit' }) if $params->{target_character_id} == 11;
        return $cb->({ ok => 0, error => 'Target is not a member of this alliance' }) if $params->{target_character_id} == 99;
        return $cb->({ ok => 0, error => 'Unknown alliance permission' }) if $params->{permission} eq 'unknown';
        $cb->({ ok => 1, result => { alliance => { private => 'secret' }, members => [] } });
    }
    sub alliance_permission_revoke ($self, $token, $params, $cb) { $self->alliance_permission_grant($token, $params, $cb) }
    sub change_game_credentials ($self, $token, $params, $cb) {
        push @{ $self->{calls} }, ['change', $token, $params];
        $cb->({ ok => 1, result => { player_id => 7, username => 'NewPilot' }, session_token => 'b' x 64 });
    }
    sub request_password_reset ($self, $params, $cb) {
        push @{ $self->{calls} }, ['request_password_reset', $params];
        # Deliberately include private fields; the adapter must not echo them.
        $cb->({ ok => 1, result => { email => 'private@example.org', token => 'secret' } });
    }
    sub reset_password ($self, $params, $cb) {
        push @{ $self->{calls} }, ['reset_password', $params];
        return $cb->({ ok => 0, error => 'Invalid or expired password reset link' })
            if $params->{token} eq 'expired';
        $cb->({ ok => 1, result => { player_id => 7, token => 'secret' } });
    }
    sub logout ($self, $token) { push @{ $self->{logouts} }, $token; return { ok => 1 } }
}

my $now = 100;
my $accounts = Local::Accounts->new;
my $http = Skynet::Web::HTTP->new(accounts => $accounts, origin => 'https://skynet.test', clock => sub { $now });

sub request (%opt) {
    my $method = delete($opt{method}) // 'POST';
    my $path = delete($opt{path}) // '/api/account/login';
    my $body = delete($opt{body}) // Skynet::Protocol::encode({ username => 'Owner', password => 'test site password' });
    my %head = (
        Host => 'skynet.test', 'X-Forwarded-Proto' => 'https',
        'X-Real-IP' => '192.0.2.1', Origin => 'https://skynet.test',
        'X-Skynet-CSRF' => '1', 'Content-Type' => 'application/json',
        %{ delete($opt{headers}) // {} },
    );
    my @headers = map { [$_, $head{$_}] } grep { defined $head{$_} } keys %head;
    push @headers, @{ delete($opt{extra_headers}) // [] };
    my $req = Local::Request->new(method => $method, target => $path, body => $body, headers => \@headers);
    my $tx = Local::Transaction->new;
    $http->handle($tx, $req);
    return $tx;
}
sub status ($tx) { $tx->{reply}{status} }
sub headers ($tx, $name) {
    return [map { $_->[1] } grep { lc($_->[0]) eq lc($name) } @{ $tx->{reply}{headers} }];
}

# A page or asset must pass the same trusted-proxy checks, but does not
# touch the account worker, read the session cookie or set a new one.
my $page = request(method => 'GET', path => '/', body => '', headers => { Origin => undef });
is(status($page), 200, 'account page available');
is_deeply(headers($page, 'content-type'), ['text/html; charset=utf-8'], 'HTML MIME type');
like($page->{reply}{body}, qr{<script src="/assets/account.js" defer></script>}, 'external script only');
like($page->{reply}{body}, qr{<link rel="stylesheet" href="/assets/account.css">}, 'external stylesheet');
like($page->{reply}{body}, qr{id="nav-settings" aria-controls="settings"}, 'settings navigation available');
like($page->{reply}{body}, qr{id="nav-administration" aria-controls="administration" hidden}, 'administration navigation hidden until authorized');
like($page->{reply}{body}, qr{id="administration"[^>]*hidden}, 'administration panel initially hidden');
like($page->{reply}{body}, qr{id="admin-account-list"[^>]*hidden}, 'account list initially hidden');
like($page->{reply}{body}, qr{<tbody id="admin-accounts"></tbody>}, 'static page contains no privileged account records');

like($page->{reply}{body}, qr{id="settings-account"[^>]*disabled hidden}, 'account settings hidden and disabled until loaded');
like($page->{reply}{body}, qr{id="settings-character"[^>]*disabled hidden}, 'character settings hidden and disabled until loaded');
for my $setting (qw(show_public_chat show_alliance_chat show_target_standing)) {
    like($page->{reply}{body}, qr{id="setting-\Q$setting\E" type="checkbox"}, "$setting checkbox available");
}
my @new_password_inputs = $page->{reply}{body} =~ /(<input\b[^>]*autocomplete="new-password"[^>]*>)/g;
is(scalar @new_password_inputs, 6, 'six new-password fields');
like($_, qr/\bminlength="10"(?:\s|>)/, 'new-password field accepts 10 characters') for @new_password_inputs;
my $csp = headers($page, 'content-security-policy')->[0];
like($csp, qr/script-src 'self'/, 'same-origin script only');
like($csp, qr/form-action 'none'/, 'native form submissions disabled');
like($csp, qr/frame-ancestors 'none'/, 'page cannot be framed');
unlike($csp, qr/unsafe-inline|unsafe-eval/, 'no relaxed script policy');
is_deeply(headers($page, 'cache-control'), ['no-store'], 'page not cached');
is_deeply(headers($page, 'set-cookie'), [], 'page sets no session cookie');
my $css = request(method => 'GET', path => '/assets/account.css', body => '');
is_deeply(headers($css, 'content-type'), ['text/css; charset=utf-8'], 'CSS MIME type');
my $js = request(method => 'GET', path => '/assets/account.js', body => '');
is_deeply(headers($js, 'content-type'), ['application/javascript; charset=utf-8'], 'script MIME type');
is(status($js), 200, 'script available');
is(status(request(method => 'GET', path => '/', body => '', headers => { 'X-Forwarded-Proto' => 'http' })),
    403, 'page requires trusted HTTPS proxy');
is(status(request(method => 'GET', path => '/assets/account.js', body => '', headers => { Host => 'evil.test' })),
    403, 'script requires trusted host');
is(status(request(method => 'POST', path => '/', body => '')), 405, 'page rejects POST');
is(status(request(method => 'GET', path => '/', body => 'x')), 400, 'page rejects request body');
is(status(request(method => 'GET', path => '/assets/../account.js', body => '')), 404, 'no arbitrary filesystem access');
is(status(request(method => 'GET', path => '/?password=test', body => '')), 404, 'no query parameters on page');
is(scalar @{ $accounts->{calls} }, 0, 'static page and assets never touch account backend');

is(status(request(headers => { Host => 'evil.test' })), 403, 'wrong host rejected');
is(status(request(headers => { 'X-Forwarded-Proto' => 'http' })), 403, 'non-HTTPS proxy scheme rejected');
is(status(request(headers => { 'X-Real-IP' => 'not an ip' })), 403, 'invalid proxy address rejected');
is(status(request(headers => { Origin => 'https://intergalactic-trade.org' })), 403, 'sibling site origin rejected');
is(status(request(headers => { Origin => undef })), 403, 'missing origin rejected');
is(status(request(headers => { Origin => 'null' })), 403, 'null origin rejected');
is(status(request(extra_headers => [['Origin', 'https://skynet.test']])), 403, 'duplicate origin rejected');
is(status(request(headers => { 'X-Skynet-CSRF' => undef })), 403, 'missing CSRF header rejected');
is(status(request(path => '/api/account/login?password=secret')), 404, 'query target refused');
is(status(request(method => 'OPTIONS')), 405, 'CORS preflight not enabled');
is(status(request(headers => { 'Content-Type' => 'text/plain' })), 415, 'non-JSON rejected');
is(status(request(headers => { 'Content-Encoding' => 'gzip' })), 415, 'compressed request rejected');
is(status(request(body => '{')), 400, 'malformed JSON rejected');
is(status(request(body => '[]')), 400, 'JSON array rejected');
is(status(request(body => 'x' x 8193)), 413, 'oversized body rejected');
is(status(request(body => '{"username":"Owner","password":"test","player_id":9}')), 400, 'unexpected account ID rejected');
is(status(request(headers => { Cookie => '__Host-skynet_session=bad' })), 400, 'malformed cookie rejected');
is(status(request(headers => { Cookie => '__Host-skynet_session=' . ('a' x 64) . '; __Host-skynet_session=' . ('b' x 64) })), 400, 'duplicate session cookie rejected');
is(scalar @{ $accounts->{calls} }, 0, 'rejected requests never reach account service');

my $login = request();
is(status($login), 200, 'valid login');
is_deeply(Skynet::Protocol::decode($login->{reply}{body}),
    { ok => 1, result => { player_id => 7, web_username => 'Owner' } }, 'safe account JSON only');
my $cookie = headers($login, 'set-cookie')->[0];
like($cookie, qr/\A__Host-skynet_session=[a-f0-9]{64}; Path=\/; Secure; HttpOnly; SameSite=Strict\z/, 'secure host-only cookie');
is_deeply(headers($login, 'cache-control'), ['no-store'], 'account responses not cached');
is_deeply(headers($login, 'access-control-allow-origin'), [], 'no CORS header');
my $old = '__Host-skynet_session=' . ('a' x 64);

is(status(request(method => 'GET', path => '/api/account', body => '', headers => { Origin => undef })), 401, 'no cookie cannot read details');
my $details = request(method => 'GET', path => '/api/account', body => '', headers => { Cookie => $old, Origin => undef });
is(status($details), 200, 'same-origin GET accepts session cookie');
is_deeply(Skynet::Protocol::decode($details->{reply}{body})->{result},
    { player_id => 7, web_username => 'Owner', game_username => 'Pilot', email => undef, pending_email => undef, is_admin => 0 }, 'safe details');

my $admin_path = '/api/admin/accounts';
my %admin_headers = (Cookie => $old, Origin => undef, 'X-Real-IP' => '192.0.2.89');
is(status(request(method => 'GET', path => $admin_path, body => '', headers => {
    'X-Real-IP' => '192.0.2.89' })), 401, 'admin list requires login');
is(status(request(method => 'GET', path => $admin_path, body => '', headers => \%admin_headers)),
    403, 'ordinary player cannot use admin list');
$accounts->{global_admin} = 1;
my $admin_list = request(method => 'GET', path => $admin_path, body => '', headers => \%admin_headers);
is(status($admin_list), 200, 'authorized admin account list');
is_deeply(Skynet::Protocol::decode($admin_list->{reply}{body})->{result}, { accounts => [
    { player_id => 7, web_username => 'Owner', game_username => 'Pilot', is_admin => 1 },
], characters => [{ id => 11, player_id => 7, name => 'Pilot', vo_character_id => undef, retired_at => undef, faction_id => 3, guild_tag => 'FAMY' }] }, 'admin list allowlists safe fields including appearance');
is(status(request(method => 'GET', path => "$admin_path?player_id=7", body => '', headers => \%admin_headers)),
    404, 'admin list has no caller query parameter');
is(status(request(method => 'GET', path => $admin_path, body => '{}', headers => \%admin_headers)),
    400, 'admin list has no caller body');
is(status(request(path => $admin_path, body => '{}', headers => \%admin_headers)), 405,
    'admin list is read-only');
is(status(request(method => 'GET', path => $admin_path, body => '', headers => {
    %admin_headers, Origin => 'https://foreign.test' })), 403, 'no cross-origin admin list');
$accounts->{global_admin} = 0;
is(status(request(method => 'GET', path => $admin_path, body => '', headers => \%admin_headers)),
    403, 'same session denied following privilege revocation');

my $link_path = '/api/admin/character-link';
my %link_headers = (Cookie => $old, 'X-Real-IP' => '192.0.2.90');
my $link_body = Skynet::Protocol::encode({ character_id => 11, vo_character_id => 12345 });
is(status(request(path => $link_path, body => $link_body, headers => { 'X-Real-IP' => '192.0.2.90' })), 401,
    'link requires website session');
is(status(request(path => $link_path, body => $link_body, headers => \%link_headers)), 403,
    'ordinary player cannot link character');
$accounts->{global_admin} = 1;
is(status(request(path => $link_path, body => $link_body, headers => { %link_headers, Origin => 'https://foreign.test' })),
    403, 'link denies foreign origin');
is(status(request(path => $link_path, body => $link_body, headers => { %link_headers, 'X-Skynet-CSRF' => undef })),
    403, 'link requires CSRF header');
is(status(request(path => $link_path, body => '{"character_id":11,"vo_character_id":12345,"player_id":7}',
    headers => \%link_headers)), 400, 'link denies caller supplied owner');
my $linked = request(path => $link_path, body => $link_body, headers => \%link_headers);
is(status($linked), 200, 'link succeeds');
is_deeply(Skynet::Protocol::decode($linked->{reply}{body})->{result}, {}, 'link acknowledgement only');
is(status(request(path => $link_path, body => '{"character_id":11,"vo_character_id":9}',
    headers => \%link_headers)), 409, 'duplicate VO ID reports conflict');
$accounts->{global_admin} = 0;

for my $operation (qw(remove)) {
    my $path = '/api/admin/character-' . $operation;
    my %headers = (Cookie => $old, 'X-Real-IP' => '192.0.2.100');
    my $body = '{"character_id":11}';
    is(status(request(path => $path, body => $body, headers => { 'X-Real-IP' => $headers{'X-Real-IP'} })),
        401, "$operation requires session");
    is(status(request(path => $path, body => $body, headers => \%headers)), 403, "$operation requires global administrator");
    $accounts->{global_admin} = 1;
    is(status(request(path => $path, body => $body, headers => { %headers, 'X-Skynet-CSRF' => undef })),
        403, "$operation requires CSRF header");
    is(status(request(path => $path, body => '{"character_id":11,"player_id":7}', headers => \%headers)),
        400, "$operation rejects caller ID");
    my $result = request(path => $path, body => $body, headers => \%headers);
    is(status($result), 200, "$operation acknowledges valid request");
    is_deeply(Skynet::Protocol::decode($result->{reply}{body})->{result}, {}, "$operation acknowledgement only");
    {
        is(status(request(path => $path, body => '{"character_id":99}', headers => \%headers)),
            409, 'leader removal reports conflict');
    }
    $accounts->{global_admin} = 0;
}

for my $obsolete (qw(retire restore)) {
    is(status(request(path => '/api/admin/character-' . $obsolete, body => '{"character_id":11}',
        headers => { Cookie => $old, 'X-Real-IP' => '192.0.2.101' })), 404, "$obsolete endpoint removed");
}

my $character_path = '/api/account/characters';
is(status(request(method => 'GET', path => $character_path, body => '')), 401, 'character list requires cookie');
my $character_list = request(method => 'GET', path => $character_path, body => '',
    headers => { Cookie => $old, Origin => undef });
is(status($character_list), 200, 'authenticated character list');
is_deeply(Skynet::Protocol::decode($character_list->{reply}{body})->{result}, { characters => [
    { id => 11, name => 'Pilot', vo_character_id => 12345, alliance_id => 5, alliance_name => 'ITO', alliance_role => 'administrator', faction_id => 3, guild_tag => 'FAMY' },
    { id => 12, name => 'Trader', alliance_id => undef, alliance_name => undef, alliance_role => undef },
] }, 'only safe character context fields returned');
is_deeply(headers($character_list, 'set-cookie'), [], 'read does not rotate session');
is(status(request(method => 'GET', path => "$character_path?player_id=8", body => '',
    headers => { Cookie => $old })), 404, 'cannot supply another player ID');
is(status(request(method => 'GET', path => $character_path, body => '{}',
    headers => { Cookie => $old })), 400, 'character list rejects body');
is(status(request(path => $character_path, body => '{}',
    headers => { Cookie => $old })), 405, 'character list is read-only');
is(status(request(method => 'GET', path => $character_path, body => '',
    headers => { Cookie => $old, Origin => 'https://evil.test' })), 403, 'character list rejects other origins');

my $create_path = '/api/alliance/create';
my $create_body = '{"character_id":12,"name":"Traders"}';
my %create_headers = (Cookie => $old, 'X-Real-IP' => '192.0.2.30');
is(status(request(path => $create_path, body => $create_body, headers => { 'X-Real-IP' => '192.0.2.30' })),
    401, 'alliance creation requires website cookie');
is(status(request(path => $create_path, body => $create_body, headers => { %create_headers, Origin => 'https://evil.test' })),
    403, 'cross-origin creation denied');
is(status(request(path => $create_path, body => $create_body, headers => { %create_headers, 'X-Skynet-CSRF' => undef })),
    403, 'creation requires CSRF header');
is(status(request(method => 'GET', path => $create_path, body => '', headers => \%create_headers)),
    405, 'GET cannot create alliance');
is(status(request(path => $create_path, body => '{"character_id":12,"name":"Traders","player_id":99}', headers => \%create_headers)),
    400, 'forged player ID rejected');
my $alliance_created = request(path => $create_path, body => $create_body, headers => \%create_headers);
is(status($alliance_created), 201, 'alliance created');
is_deeply(Skynet::Protocol::decode($alliance_created->{reply}{body})->{result}, {
    alliance => { id => 6, name => 'Traders', admin_character_id => 12, role => 'administrator' },
}, 'only public alliance context returned');
is_deeply(headers($alliance_created, 'set-cookie'), [], 'creation retains website session');
is_deeply($accounts->{calls}[-1], ['create_alliance', 'a' x 64, { character_id => 12, name => 'Traders' }],
    'adapter forwards only intended fields');
for my $case ([99, 'Traders', 404], [12, 'Taken', 409], [11, 'Other', 409], [12, 'Timeout', 503]) {
    my ($id, $name, $status) = @$case;
    is(status(request(path => $create_path, body => Skynet::Protocol::encode({ character_id => $id, name => $name }),
        headers => \%create_headers)), $status, "creation status $status");
}

# Every invitation route has a fixed field allowlist and the same session/CSRF policy.
my %invite_headers = (Cookie => $old, 'X-Real-IP' => '192.0.2.32');
for my $case (
    ['status', { character_id => 11 }, 200, { alliance => { id => 5, name => 'ITO',
        admin_character_id => 11, role => 'administrator', permissions => ['invite'] },
        members => [{ id => 11, name => 'Pilot', role => 'administrator', faction_id => 3, guild_tag => 'FAMY', permissions => ['invite'] },
            { id => 12, name => 'Trader', role => 'member', faction_id => 1, guild_tag => '', permissions => [] }] }],
    ['status', { character_id => 12 }, 200, { alliance => { id => 5, name => 'ITO',
        admin_character_id => 11, role => 'member', permissions => [] },
        members => [{ id => 11, name => 'Pilot', role => 'administrator', faction_id => 3, guild_tag => 'FAMY' },
            { id => 12, name => 'Trader', role => 'member', faction_id => 1, guild_tag => '' }] }],
    ['find-character', { character_id => 11, name => 'Trader' }, 200, { characters => [{ id => 12, name => 'Trader', faction_id => 1, guild_tag => '' }] }],
    ['invite', { character_id => 11, target_character_id => 12 }, 201,
        { invitation => { id => 17, alliance_id => 5, character_id => 12 } }],
    ['invitations', { character_id => 12 }, 200, { invitations => [{ id => 17, alliance_id => 5,
        alliance_name => 'ITO', invited_by => 'Pilot', invited_by_faction_id => 3, invited_by_guild_tag => 'FAMY' }] }],
    ['accept', { character_id => 12, invitation_id => 17 }, 200,
        { alliance => { id => 5, name => 'ITO', admin_character_id => 11, role => 'member' } }],
    ['decline', { character_id => 12, invitation_id => 17 }, 200, {}],
    ['leave', { character_id => 12 }, 200, {}],
    ['remove', { character_id => 11, target_character_id => 12 }, 200, {}],
) {
    my ($route, $fields, $expected, $result) = @$case;
    my $path = "/api/alliance/$route";
    my $body = Skynet::Protocol::encode($fields);
    is(status(request(path => $path, body => $body, headers => { 'X-Real-IP' => '192.0.2.32' })), 401, "$route requires session");
    is(status(request(path => $path, body => $body, headers => { %invite_headers, Origin => 'https://other.test' })),
        403, "$route denies cross-origin requests");
    is(status(request(path => $path, body => Skynet::Protocol::encode({ %$fields, player_id => 99 }), headers => \%invite_headers)),
        400, "$route rejects forged owner field");
    my $reply = request(path => $path, body => $body, headers => \%invite_headers);
    is(status($reply), $expected, "$route succeeds");
    is_deeply(Skynet::Protocol::decode($reply->{reply}{body})->{result}, $result, "$route safe response");
}
is(status(request(path => '/api/alliance/invite', body => '{"character_id":12,"target_character_id":99}', headers => \%invite_headers)),
    403, 'invitation permission failure mapped');
my $same_alliance_invite = request(path => '/api/alliance/invite',
    body => '{"character_id":11,"target_character_id":11}', headers => \%invite_headers);
is(status($same_alliance_invite), 409, 'same alliance invitation conflict');
is(Skynet::Protocol::decode($same_alliance_invite->{reply}{body})->{error},
    'Target already belongs to this alliance', 'same alliance error text is preserved');
is(status(request(path => '/api/alliance/decline', body => '{"character_id":12,"invitation_id":99}', headers => \%invite_headers)),
    404, 'unknown invitation mapped');

for my $case (
    ['leave', { character_id => 11 }, 409],
    ['remove', { character_id => 12, target_character_id => 11 }, 403],
    ['remove', { character_id => 11, target_character_id => 11 }, 409],
    ['remove', { character_id => 11, target_character_id => 99 }, 404],
) {
    my ($route, $fields, $expected) = @$case;
    is(status(request(path => "/api/alliance/$route", body => Skynet::Protocol::encode($fields),
        headers => \%invite_headers)), $expected, "$route correctly rejects unauthorized or invalid target");
}

my %permission_headers = (Cookie => $old, 'X-Real-IP' => '192.0.2.34');
for my $route ('permission-grant', 'permission-revoke') {
    my $path = "/api/alliance/$route";
    my $fields = { character_id => 11, target_character_id => 12, permission => 'invite' };
    my $body = Skynet::Protocol::encode($fields);
    is(status(request(path => $path, body => $body, headers => { 'X-Real-IP' => '192.0.2.34' })), 401, "$route requires session");
    is(status(request(path => $path, body => $body, headers => { %permission_headers, Origin => 'https://other.test' })),
        403, "$route denies foreign origin");
    is(status(request(path => $path, body => Skynet::Protocol::encode({ %$fields, player_id => 99 }),
        headers => \%permission_headers)), 400, "$route denies forged owner");
    my $reply = request(path => $path, body => $body, headers => \%permission_headers);
    is(status($reply), 200, "$route succeeds");
    is_deeply(Skynet::Protocol::decode($reply->{reply}{body})->{result}, {}, "$route acknowledgement only");
}
for my $case ([12, 11, 'invite', 403], [11, 11, 'invite', 409],
    [11, 99, 'invite', 404], [11, 12, 'unknown', 400]) {
    my ($actor, $target, $permission, $expected) = @$case;
    is(status(request(path => '/api/alliance/permission-grant',
        body => Skynet::Protocol::encode({ character_id => $actor, target_character_id => $target, permission => $permission }),
        headers => \%permission_headers)), $expected, 'permission failure mapped');
}
my %transfer_headers = (Cookie => $old, 'X-Real-IP' => '192.0.2.35');
my $transfer_body = '{"character_id":11,"target_character_id":12}';
is(status(request(path => '/api/alliance/transfer', body => $transfer_body,
    headers => { 'X-Real-IP' => '192.0.2.35' })), 401, 'transfer requires session');
is(status(request(path => '/api/alliance/transfer', body => $transfer_body,
    headers => { %transfer_headers, Origin => 'https://other.test' })), 403, 'transfer denies foreign origin');
is(status(request(path => '/api/alliance/transfer', body => '{"character_id":11,"target_character_id":12,"player_id":99}',
    headers => \%transfer_headers)), 400, 'transfer rejects forged identity');
my $transfer = request(path => '/api/alliance/transfer', body => $transfer_body, headers => \%transfer_headers);
is(status($transfer), 200, 'transfer succeeds');
is_deeply(Skynet::Protocol::decode($transfer->{reply}{body})->{result}, {}, 'transfer acknowledgement only');
for my $case ([12, 11, 403], [11, 11, 409], [11, 99, 404]) {
    my ($actor, $target, $expected) = @$case;
    is(status(request(path => '/api/alliance/transfer',
        body => Skynet::Protocol::encode({ character_id => $actor, target_character_id => $target }),
        headers => \%transfer_headers)), $expected, 'transfer error mapped');
}
my %contribution_headers = (Cookie => $old, 'X-Real-IP' => '192.0.2.37');
my %identity = (character_id => 11, alliance_id => 5);
for my $case (
    ['contribution-list', { %identity }, { offers => [{ id => 7, state => 'pending', copied => 0,
        source_name => 'ITO', target_name => 'Traders', direction => 'outgoing' }] }],
    ['contribution-offer', { %identity, name => 'Traders' }, {}],
    ['contribution-accept', { %identity, offer_id => 7 }, { copied => 5 }],
    ['contribution-decline', { %identity, offer_id => 7 }, {}],
    ['contribution-cancel', { %identity, offer_id => 7 }, {}],
    ['contribute-public', { %identity }, { copied => 5 }],
    ['disband', { %identity, disposition => 'public' }, { copied => 5 }],
) {
    my ($route, $fields, $result) = @$case;
    my $path = "/api/alliance/$route";
    my $body = Skynet::Protocol::encode($fields);
    is(status(request(path => $path, body => $body, headers => { 'X-Real-IP' => '192.0.2.37' })), 401, "$route requires session");
    is(status(request(path => $path, body => $body, headers => { %contribution_headers, Origin => 'https://other.test' })),
        403, "$route denies foreign origin");
    is(status(request(path => $path, body => Skynet::Protocol::encode({ %$fields, player_id => 99 }),
        headers => \%contribution_headers)), 400, "$route rejects forged owner");
    my $reply = request(path => $path, body => $body, headers => \%contribution_headers);
    is(status($reply), 200, "$route succeeds");
    is_deeply(Skynet::Protocol::decode($reply->{reply}{body})->{result}, $result, "$route safe response");
}
for my $case (
    ['contribution-accept', { %identity, offer_id => 99 }, 404],
    ['contribute-public', { %identity, character_id => 12 }, 403],
    ['disband', { %identity, alliance_id => 99, disposition => 'public' }, 409],
    ['disband', { %identity, disposition => 'invalid' }, 400],
) {
    my ($route, $fields, $expected) = @$case;
    is(status(request(path => "/api/alliance/$route", body => Skynet::Protocol::encode($fields),
        headers => \%contribution_headers)), $expected, "$route error mapped");
}
my %settings_headers = (Cookie => $old, 'X-Real-IP' => '192.0.2.36');
for my $case (
    ['get', '{"character_id":12}'],
    ['set', '{"name":"show_public_chat","value":0}'],
) {
    my ($route, $body) = @$case;
    my $path = "/api/settings/$route";
    is(status(request(path => $path, body => $body, headers => { 'X-Real-IP' => '192.0.2.36' })),
        401, "settings $route requires session");
    is(status(request(path => $path, body => $body, headers => { %settings_headers, Origin => 'https://other.test' })),
        403, "settings $route rejects foreign origin");
    is(status(request(path => $path, body => '{"player_id":99}', headers => \%settings_headers)),
        400, "settings $route rejects forged owner");
    my $reply = request(path => $path, body => $body, headers => \%settings_headers);
    is(status($reply), 200, "settings $route succeeds");
    is_deeply(Skynet::Protocol::decode($reply->{reply}{body})->{result}, $route eq 'get' ? {
        character_id => 12, account => { show_public_chat => 1, show_alliance_chat => 1 },
        character => { show_target_standing => 1 }
    } : {}, "settings $route safe response");
}
is(status(request(path => '/api/settings/get', body => '{"character_id":99}', headers => \%settings_headers)),
    404, 'foreign settings character rejected');
is(status(request(path => '/api/settings/set', body => '{"name":"password","value":1}', headers => \%settings_headers)),
    400, 'unknown setting rejected');
is(status(request(path => '/api/settings/set', body => '{"name":"show_public_chat","value":2}', headers => \%settings_headers)),
    400, 'invalid setting value rejected');

my $change = request(path => '/api/account/game-credentials', headers => { Cookie => $old },
    body => '{"web_password":"test","game_username":"NewPilot","game_password":"new test password"}');
is(status($change), 200, 'change accepted with cookie and same origin');
like(headers($change, 'set-cookie')->[0], qr/\A__Host-skynet_session=b{64};/, 'rotation replaces session cookie');
is_deeply(Skynet::Protocol::decode($change->{reply}{body})->{result},
    { player_id => 7, game_username => 'NewPilot' }, 'new game name, no session token');
my $logout = request(path => '/api/account/logout', headers => { Cookie => $old }, body => '{}');
is(status($logout), 200, 'logout succeeds');
like(headers($logout, 'set-cookie')->[0], qr/Max-Age=0\z/, 'logout clears cookie');

# Case variants and IP changes cannot bypass the username limit.
# The first login above already charged one username attempt.
for (1..7) {
    is(status(request(headers => { 'X-Real-IP' => '192.0.2.2' },
        body => '{"username":"OWNER","password":"test"}')), 200, 'login within fixed window');
}
is(status(request(headers => { 'X-Real-IP' => '192.0.2.3' })), 429, 'username limit spans addresses and case');
$now += 60;
is(status(request()), 200, 'limit expires');
for (1..3) {
    is(status(request(path => '/api/account/register', body => '{"web_username":"Owner"}')), 201, 'signup within rate limit');
}
is(status(request(path => '/api/account/register', body => '{"web_username":"Owner"}')), 429, 'signup rate limit enforced');

# Recovery uses the same proxy/CSRF policy without requiring a cookie.
my $recovery_path = '/api/account/password/request';
my $request_body = '{"username":"Owner","email":"owner@example.org"}';
is(status(request(path => $recovery_path, body => $request_body, headers => { Origin => 'https://other.test' })),
    403, 'cross-origin reset request rejected');
my $recovery = request(path => $recovery_path, body => $request_body);
is(status($recovery), 200, 'reset request permitted without session');
is_deeply(Skynet::Protocol::decode($recovery->{reply}{body}), { ok => 1, result => {} },
    'generic reset acknowledgement hides private fields');
for my $ip ('192.0.2.9', '192.0.2.10') {
    is(status(request(path => $recovery_path, body => $request_body, headers => { 'X-Real-IP' => $ip })),
        200, 'reset request within name limit');
}
is(status(request(path => $recovery_path, body => '{"username":"OWNER","email":"owner@example.org"}',
    headers => { 'X-Real-IP' => '192.0.2.11' })), 429, 'reset request username limit spans addresses and case');
my $reset_path = '/api/account/password/reset';
my $reset_body = '{"token":"test","web_password":"new password"}';
is(status(request(method => 'GET', path => $reset_path, body => '')), 405, 'GET rejected for reset');
is(status(request(path => $reset_path, body => $reset_body, headers => { 'X-Skynet-CSRF' => undef })),
    403, 'reset requires anti-CSRF header');
is(status(request(path => $reset_path, body => '{"token":"expired","web_password":"new password"}')),
    410, 'expired reset link maps to 410');
my $reset = request(path => $reset_path, body => $reset_body);
is(status($reset), 200, 'reset without website session');
is_deeply(Skynet::Protocol::decode($reset->{reply}{body}), { ok => 1, result => {} }, 'reset returns no account data');
is_deeply(headers($reset, 'set-cookie'), [], 'reset does not issue cookie');

# A late successful login must not leave a usable orphan session after disconnect.
$accounts->{delay} = 1;
my $pending = request(body => '{"username":"Other","password":"test"}');
ok(!$pending->{reply}, 'adapter can wait for asynchronous response');
$pending->disconnect;
$accounts->{pending}->({ ok => 1, result => { player_id => 8, username => 'Other' }, session_token => 'c' x 64 });
is($accounts->{logouts}[-1], 'c' x 64, 'undelivered session revoked');
ok(!$pending->{reply}, 'closed transaction receives no response');

$http->stop;
is(status(request()), 503, 'shutdown stops admitting requests');

done_testing;
