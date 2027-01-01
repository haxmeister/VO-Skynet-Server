package Skynet::Web::Accounts;

use v5.36;
use Carp qw(croak);
use Digest::SHA qw(sha256_hex);
use Scalar::Util qw(weaken);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use Skynet::Mail::Template;
use Skynet::Settings;

use constant MIN_PASSWORD => 10;
use constant MAX_PASSWORD => 256;

# Keep website sessions in the main process; only the worker hashes or verifies passwords.
sub new ($class, %option) {
    my $server = delete $option{server} or croak 'server is required';
    my $mail = delete $option{mail};
    my $website = delete($option{website}) // Skynet::Mail::Template::WEBSITE;
    croak 'Invalid website URL' unless Skynet::Mail::Template::valid_website($website);
    my $idle = delete($option{idle_timeout}) // 1800;
    my $lifetime = delete($option{lifetime}) // 43_200;
    my $max = delete($option{max_sessions}) // 1024;
    my $clock = delete($option{clock}) // sub { clock_gettime(CLOCK_MONOTONIC) };
    croak 'Unknown web account options' if %option;
    croak 'Invalid session limits'
        unless $idle > 0 && $lifetime >= $idle && $max =~ /\A[1-9][0-9]*\z/;
    croak 'clock must be a code reference' unless ref($clock) eq 'CODE';
    my $self = bless {
        server => $server, mail => $mail, website => $website, idle => $idle, lifetime => $lifetime,
        max_sessions => $max, clock => $clock, sessions => {},
    }, $class;
    weaken($self->{server});
    return $self;
}

# Validate user input before sending work to the database process.
sub _valid_username ($username) {
    return defined($username) && !ref($username) && $username =~ /\A[A-Za-z0-9_]{3,32}\z/;
}

# Allow old website passwords on login, but enforce length limits on new ones.
sub _valid_password ($password, $minimum = 1) {
    return defined($password) && !ref($password)
        && length($password) >= $minimum && length($password) <= MAX_PASSWORD;
}

# Return a consistent result envelope to the private caller.
sub _error ($message) { return { ok => 0, error => $message } }

# Generate a 256-bit opaque token with the kernel random source.
sub _random_token () {
    open my $random, '<:raw', '/dev/urandom' or die "Cannot open random source\n";
    my $bytes = '';
    while (length($bytes) < 32) {
        my $n = read($random, my $chunk, 32 - length($bytes));
        die "Cannot read random source\n" unless $n;
        $bytes .= $chunk;
    }
    close $random;
    return unpack('H*', $bytes);
}

# Accept only the exact token format that we issue.
sub _token_key ($token) {
    return unless defined($token) && !ref($token) && $token =~ /\A[0-9a-f]{64}\z/;
    return sha256_hex($token);
}

# Enforce both inactivity and absolute expiry on the server.
sub _expired ($self, $session, $now) {
    return $now - $session->{last_seen} >= $self->{idle}
        || $now - $session->{created_at} >= $self->{lifetime};
}

# Look up an active session, optionally counting an incoming request as activity.
sub _session ($self, $token, $touch = 1) {
    my $key = _token_key($token) or return;
    my $session = $self->{sessions}{$key} or return;
    my $now = $self->{clock}->();
    if ($self->_expired($session, $now)) {
        delete $self->{sessions}{$key};
        return;
    }
    $session->{last_seen} = $now if $touch;
    return $session;
}

# Issue a new session after authentication; retain only its token hash.
sub _issue ($self, $player_id) {
    my $now = $self->{clock}->();
    for my $key (keys %{ $self->{sessions} }) {
        delete $self->{sessions}{$key}
            if $self->_expired($self->{sessions}{$key}, $now);
    }
    return if keys(%{ $self->{sessions} }) >= $self->{max_sessions};
    my ($token, $key);
    do {
        $token = _random_token();
        $key = _token_key($token);
    } while exists $self->{sessions}{$key};
    $self->{sessions}{$key} = {
        player_id => $player_id, created_at => $now, last_seen => $now,
    };
    return $token;
}

# Send only explicitly supported private operations to the single database worker.
sub _request ($self, $operation, $params, $callback) {
    my $server = $self->{server};
    my $db = $server ? $server->database : undef;
    return $callback->(_error('Database unavailable')) unless $db;
    return $db->request($operation, $params, $callback);
}

# Queue only after SQLite has committed the pending token. Delivery is
# independent of the HTTP transaction; a failed send can be retried in settings.
sub _send_account_link ($self, $kind, $email, $token) {
    return 0 unless $self->{mail};
    my $fragment = $kind eq 'verification' ? '#verify=' : '#reset=';
    my $job = eval {
        $self->{mail}->send({
            kind => $kind, to => $email, url => $self->{website} . $fragment . $token,
        }, sub ($reply) {
            warn "Account email delivery failed\n" unless $reply->{ok};
        });
    };
    return defined($job) ? 1 : 0;
}

# Create a new account with both sets of credentials. Signup does not log in.
sub register ($self, $params, $callback) {
    croak 'params must be a hash reference' unless ref($params) eq 'HASH';
    croak 'callback must be a code reference' unless ref($callback) eq 'CODE';
    my ($web_user, $web_pass, $game_user, $game_pass) =
        @$params{qw(web_username web_password game_username game_password)};
    return $callback->(_error('Use usernames of 3-32 letters, numbers or underscores'))
        unless _valid_username($web_user) && _valid_username($game_user);
    return $callback->(_error('New passwords must contain 10-256 characters'))
        unless _valid_password($web_pass, MIN_PASSWORD) && _valid_password($game_pass, MIN_PASSWORD);
    return $callback->(_error('Website and game passwords must be different'))
        if $web_pass eq $game_pass;
    my %fields = (
        web_username => $web_user, web_password => $web_pass,
        game_username => $game_user, game_password => $game_pass,
    );
    # The actual website requires an address. Keep trusted non-web development
    # callers working without setting up an SMTP account.
    return $self->_request('private.account.register_managed', \%fields, $callback)
        unless $self->{mail} || exists $params->{email};
    return $callback->(_error('Invalid email address'))
        unless Skynet::Mail::Template::valid_address($params->{email});
    return $callback->(_error('Mail service unavailable')) unless $self->{mail};
    my $email = $params->{email};
    my $token = eval { _random_token() };
    return $callback->(_error('Mail service unavailable')) unless defined $token;
    $fields{email} = $email;
    $fields{email_token_hash} = _token_key($token);
    return $self->_request('private.account.register_managed', \%fields, sub ($reply) {
        return $callback->($reply) unless $reply->{ok};
        $reply->{result}{verification_queued} = $self->_send_account_link('verification', $email, $token);
        return $callback->($reply);
    });
}

# Verify website credentials in the worker and create a fresh website session.
# session_token is private output for the future HTTP cookie adapter, not JSON.
sub login ($self, $params, $callback) {
    croak 'params must be a hash reference' unless ref($params) eq 'HASH';
    croak 'callback must be a code reference' unless ref($callback) eq 'CODE';
    my ($username, $password) = @$params{qw(username password)};
    return $callback->(_error('Invalid username or password'))
        unless _valid_username($username) && _valid_password($password);
    return $self->_request('private.account.login_web', {
        username => $username, password => $password,
    }, sub ($reply) {
        return $callback->($reply) unless $reply->{ok};
        my $account = $reply->{result};
        my $token = eval { $self->_issue($account->{player_id}) };
        return $callback->(_error('Website session unavailable')) unless defined $token;
        return $callback->({
            ok => 1, result => $account, session_token => $token,
        });
    });
}

# Read only the account that owns this session, ignoring any browser-supplied ID.
# Recheck the same session before returning private data from the worker.
sub _account_read ($self, $token, $operation, $callback) {
    croak 'callback must be a code reference' unless ref($callback) eq 'CODE';
    my $session = $self->_session($token)
        or return $callback->(_error('Website login required'));
    return $self->_request($operation, {
        player_id => $session->{player_id},
    }, sub ($reply) {
        my $current = $self->_session($token, 0);
        return $callback->(_error('Website login required'))
            unless $current && $current == $session;
        return $callback->($reply);
    });
}

sub details ($self, $token, $callback) {
    return $self->_account_read($token, 'private.account.web_details', $callback);
}

# Only the authenticated website session supplies the caller's player ID.
# The database checks the administrator flag on every request.
sub admin_accounts ($self, $token, $callback) {
    return $self->_account_read($token, 'private.admin.accounts', $callback);
}

# A local database transaction checks the live administrator privilege and
# performs the link. No browser field can choose the acting account.
sub admin_link_character ($self, $token, $params, $callback) {
    croak 'params must be a hash reference' unless ref($params) eq 'HASH';
    croak 'callback must be a code reference' unless ref($callback) eq 'CODE';
    my $session = $self->_session($token)
        or return $callback->(_error('Website login required'));
    my ($id, $vo_id) = @$params{qw(character_id vo_character_id)};
    return $callback->(_error('Invalid character ID'))
        unless defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]{0,14}\z/;
    return $callback->(_error('Invalid VO character ID'))
        unless defined($vo_id) && !ref($vo_id) && $vo_id =~ /\A[1-9][0-9]{0,14}\z/;
    return $self->_request('private.admin.link_character', {
        player_id => $session->{player_id}, character_id => 0 + $id, vo_character_id => 0 + $vo_id,
    }, sub ($reply) {
        my $current = $self->_session($token, 0);
        return $callback->(_error('Website login required'))
            unless $current && $current == $session;
        return $callback->($reply);
    });
}

# Authorize before blocking live sessions. The worker checks the role again
# in the write transaction, and settlement is independent of the web session.
sub admin_remove_character ($self, $token, $params, $callback) {
    croak 'params must be a hash reference' unless ref($params) eq 'HASH';
    croak 'callback must be a code reference' unless ref($callback) eq 'CODE';
    my $session = $self->_session($token)
        or return $callback->(_error('Website login required'));
    my $id = $params->{character_id};
    return $callback->(_error('Invalid character ID'))
        unless defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]{0,14}\z/;
    my $identity = { player_id => $session->{player_id}, character_id => 0 + $id };
    return $self->_request('private.admin.character_access', $identity, sub ($authorized) {
        my $current = $self->_session($token, 0);
        return $callback->(_error('Website login required'))
            unless $current && $current == $session;
        return $callback->($authorized) unless $authorized->{ok};
        my $server = $self->{server} or return $callback->(_error('Server unavailable'));
        return $server->remove_character($identity, sub ($reply) {
            my $active = $self->_session($token, 0);
            return $callback->(_error('Website login required'))
                unless $active && $active == $session;
            return $callback->($reply);
        });
    });
}

sub characters ($self, $token, $callback) {
    return $self->_account_read($token, 'private.account.web_characters', $callback);
}

# Read or save settings for the website owner, optionally for one owned
# character. Omission of character_id means account scope, not a wildcard.
sub _settings_operation ($self, $token, $params, $callback, $write) {
    croak 'params must be a hash reference' unless ref($params) eq 'HASH';
    croak 'callback must be a code reference' unless ref($callback) eq 'CODE';
    my $session = $self->_session($token)
        or return $callback->(_error('Website login required'));
    my %identity = (player_id => $session->{player_id});
    if (exists $params->{character_id}) {
        my $id = $params->{character_id};
        return $callback->(_error('Invalid character ID'))
            unless defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]{0,14}\z/;
        $identity{character_id} = 0 + $id;
    }
    my $respond = sub ($reply) {
        my $active = $self->_session($token, 0);
        return $callback->(_error('Website login required'))
            unless $active && $active == $session;
        return $callback->($reply);
    };
    return $self->_request('settings.get', \%identity, $respond) unless $write;
    my $scope = exists($identity{character_id}) ? 'character' : 'account';
    my ($value, $error) = Skynet::Settings::normalize($scope, $params->{name}, $params->{value});
    return $callback->(_error($error)) if defined $error;
    my $server = $self->{server} or return $callback->(_error('Server unavailable'));
    my $database = $server->database or return $callback->(_error('Database unavailable'));
    weaken($server);
    # Notify only after settlement, including a late or uncertain write.
    # The event carries no preference data; clients fetch their own snapshot.
    return $database->request('private.settings.set', {
        %identity, name => $params->{name}, value => $value,
    }, $respond, sub ($reply, $confirmed) {
        return unless $server && ($reply->{ok} || !$confirmed);
        $server->broadcast({ action => 'settings.invalidated', scope => $scope },
            %identity, require_character => 1);
    });
}

sub settings_get ($self, $token, $params, $callback) {
    return $self->_settings_operation($token, $params, $callback, 0);
}

sub settings_set ($self, $token, $params, $callback) {
    return $self->_settings_operation($token, $params, $callback, 1);
}

# Run only named alliance operations for a character owned by the website
# session. The worker checks ownership and alliance permissions.
sub _alliance_operation ($self, $token, $params, $callback, $operation, @required_fields) {
    croak 'params must be a hash reference' unless ref($params) eq 'HASH';
    croak 'callback must be a code reference' unless ref($callback) eq 'CODE';
    my $session = $self->_session($token)
        or return $callback->(_error('Website login required'));
    my $id = $params->{character_id};
    return $callback->(_error('Invalid character ID'))
        unless defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]{0,14}\z/;
    $id = 0 + $id;
    my %identity = (player_id => $session->{player_id}, character_id => $id);
    my %fields;
    for my $field (@required_fields) {
        my $value = $params->{$field};
        if ($field eq 'name') {
            return $callback->(_error($operation eq 'alliance.create' || $operation eq 'private.alliance.contribution_offer'
                ? 'Alliance name must be nonblank and at most 64 characters' : 'Character name required'))
                unless defined($value) && !ref($value) && $value =~ /\S/
                    && ($operation !~ /(?:alliance\.create|contribution_offer)\z/ || length($value) <= 64);
        }
        elsif ($field eq 'disposition') {
            return $callback->(_error('Invalid disband disposition'))
                unless defined($value) && !ref($value) && $value =~ /\A(?:public|discard)\z/;
        }
        elsif ($field eq 'permission') {
            return $callback->(_error('Invalid permission'))
                unless defined($value) && !ref($value) && $value =~ /\A[a-z][a-z0-9_]{0,31}\z/;
        }
        else {
            return $callback->(_error("Invalid $field"))
                unless defined($value) && !ref($value) && $value =~ /\A[1-9][0-9]{0,14}\z/;
            $value = 0 + $value;
        }
        $fields{$field} = $value;
    }
    my $respond = sub ($reply) {
        my $active = $self->_session($token, 0);
        return $callback->(_error('Website login required'))
            unless $active && $active == $session;
        return $callback->($reply);
    };

    # Status, lookup, invitations, invite and decline do not alter live
    # membership. The existing worker methods enforce the selected identity.
    my $permission_change = $operation =~ /\Aalliance\.permission_(?:grant|revoke)\z/;
    my $transfer = $operation eq 'private.alliance.transfer';
    my $disband = $operation eq 'private.alliance.disband';
    if (!$disband && !$transfer && !$permission_change && $operation !~ /\Aalliance\.(?:create|accept|leave|remove)\z/) {
        return $self->_request($operation, { %identity, %fields }, $respond);
    }

    # Check ownership before pausing live sessions. A forged character ID
    # must not interfere with another player's alliance delivery.
    # Removal must first prove the caller administers the target's alliance,
    # not merely owns the selected character. Never pause an unrelated target.
    my $preflight = ($operation eq 'alliance.remove' || $permission_change || $transfer || $disband) ? 'alliance.status' : 'account.character_select';
    return $self->_request($preflight, \%identity, sub ($owned) {
        my $current = $self->_session($token, 0);
        return $callback->(_error('Website login required'))
            unless $current && $current == $session;
        return $callback->($owned) unless $owned->{ok};
        my $affected_id = $id;
        my $current_alliance;
        if ($operation eq 'alliance.remove' || $permission_change || $transfer) {
            my $alliance = $owned->{result}{alliance};
            return $callback->(_error('Alliance administrator required'))
                unless $alliance && $alliance->{role} eq 'administrator';
            $affected_id = $fields{target_character_id};
            return $callback->(_error($permission_change ? 'Administrator permissions are implicit'
                : $transfer ? 'Cannot transfer administration to yourself' : 'Cannot remove the administrator'))
                if $affected_id == $id;
            return $callback->(_error('Unknown alliance permission'))
                if $permission_change && !grep { $_ eq $fields{permission} } @{ $alliance->{permissions} };
            return $callback->(_error('Target is not a member of this alliance'))
                unless grep { $_->{id} == $affected_id && $_->{role} eq 'member' } @{ $owned->{result}{members} };
            $current_alliance = $alliance->{id};
        }
        elsif ($disband) {
            my $alliance = $owned->{result}{alliance};
            return $callback->(_error('Alliance administrator required'))
                unless $alliance && $alliance->{role} eq 'administrator';
            return $callback->(_error('Alliance membership changed; refresh'))
                unless $alliance->{id} == $fields{alliance_id};
            return $callback->(_error('Transfer administration before disbanding'))
                if @{ $owned->{result}{members} } != 1;
        }
        elsif ($operation eq 'alliance.leave') {
            return $callback->(_error('Character is not in an alliance'))
                unless defined $owned->{result}{alliance_id};
            return $callback->(_error('Administrator cannot leave until administration is transferred'))
                if $owned->{result}{admin_character_id} == $id;
        }
        else {
            return $callback->(_error('Character already belongs to an alliance'))
                if defined $owned->{result}{alliance_id};
        }
        my $server = $self->{server}
            or return $callback->(_error('Server unavailable'));
        my $database = $server->database
            or return $callback->(_error('Database unavailable'));
        if ($permission_change) {
            # The database rechecks administrator authority and target membership.
            # Standing/warranty access is cached by clients: invalidate on success
            # or uncertain completion, even when the website session has ended.
            my $settled;
            if ($fields{permission} =~ /\A(?:presence_read|sighting_report|sighting_receive)\z/) {
                my $presence = $fields{permission} eq 'presence_read';
                return $callback->(_error($presence ? 'Presence access change pending' : 'Sighting access change pending'))
                    unless $presence ? $server->presence->begin_access_change($affected_id, $current_alliance)
                        : $server->begin_sighting_access_change($affected_id, $current_alliance);
                weaken($server);
                $settled = sub ($reply, $confirmed) {
                    return unless $server;
                    $presence ? $server->presence->finish_access_change($affected_id)
                        : $server->finish_sighting_access_change($affected_id);
                };
            }
            else { weaken($server) }
            if ($fields{permission} =~ /\A(?:standing_(?:read|write)|warranty_write)\z/) {
                $settled = sub ($reply, $confirmed) {
                    $server->invalidate_standing_access($affected_id) if $server && ($reply->{ok} || !$confirmed);
                };
            }
            return $database->request($operation, { %identity, %fields }, $respond, $settled);
        }
        if ($operation eq 'alliance.remove' || $transfer) {
            my $target = $server->active_character($affected_id);
            return $callback->(_error('Target is not a member of this alliance'))
                if $target && (!defined($target->alliance_id) || $target->alliance_id != $current_alliance);
        }
        # Transfer changes the authority of both characters. Acquire both
        # pauses together; a busy target must not leave the caller paused.
        my @affected = $transfer ? ($id, $affected_id) : ($affected_id);
        return $callback->(_error('Membership change pending'))
            unless $server->begin_membership_change(@affected);
        weaken($server);

        # Reuse the game transaction. Settle even after timeout or sign-out.
        return $database->request($operation, { %identity, %fields }, $respond,
            sub ($reply, $confirmed) {
                return unless $server;
                # A removal returns the administrator's remaining alliance,
                # not the removed character's new membership.
                my $alliance = $reply->{ok} && $operation ne 'alliance.remove'
                    ? $reply->{result}{alliance} : undef;
                # Character membership uses the shared admin_character_id,
                # not the role of the character who requested the change.
                $server->finish_membership_change($_, $reply, $confirmed, $alliance) for @affected;
            });
    });
}

sub create_alliance ($self, $token, $params, $callback) {
    return $self->_alliance_operation($token, $params, $callback, 'alliance.create', 'name');
}
sub alliance_status ($self, $token, $params, $callback) {
    return $self->_alliance_operation($token, $params, $callback, 'alliance.status');
}
sub alliance_find_character ($self, $token, $params, $callback) {
    return $self->_alliance_operation($token, $params, $callback, 'alliance.find_character', 'name');
}
sub alliance_invite ($self, $token, $params, $callback) {
    return $self->_alliance_operation($token, $params, $callback, 'alliance.invite', 'target_character_id');
}
sub alliance_invitations ($self, $token, $params, $callback) {
    return $self->_alliance_operation($token, $params, $callback, 'alliance.invitations');
}
sub alliance_accept ($self, $token, $params, $callback) {
    return $self->_alliance_operation($token, $params, $callback, 'alliance.accept', 'invitation_id');
}
sub alliance_decline ($self, $token, $params, $callback) {
    return $self->_alliance_operation($token, $params, $callback, 'alliance.decline', 'invitation_id');
}

sub alliance_leave ($self, $token, $params, $callback) {
    return $self->_alliance_operation($token, $params, $callback, 'alliance.leave');
}
sub alliance_remove ($self, $token, $params, $callback) {
    return $self->_alliance_operation($token, $params, $callback, 'alliance.remove', 'target_character_id');
}

sub alliance_transfer ($self, $token, $params, $callback) {
    return $self->_alliance_operation($token, $params, $callback, 'private.alliance.transfer', 'target_character_id');
}

# Destructive and contribution actions are website-only and require the
# alliance ID the administrator saw before confirming.
sub alliance_disband ($self, $token, $params, $callback) {
    return $self->_alliance_operation($token, $params, $callback, 'private.alliance.disband', 'alliance_id', 'disposition');
}
sub alliance_contribute_public ($self, $token, $params, $callback) {
    return $self->_alliance_operation($token, $params, $callback, 'private.alliance.contribute_public', 'alliance_id');
}
sub alliance_contribution_list ($self, $token, $params, $callback) {
    return $self->_alliance_operation($token, $params, $callback, 'private.alliance.contribution_list', 'alliance_id');
}
sub alliance_contribution_offer ($self, $token, $params, $callback) {
    return $self->_alliance_operation($token, $params, $callback, 'private.alliance.contribution_offer', 'alliance_id', 'name');
}
sub alliance_contribution_accept ($self, $token, $params, $callback) {
    return $self->_alliance_operation($token, $params, $callback, 'private.alliance.contribution_accept', 'alliance_id', 'offer_id');
}
sub alliance_contribution_decline ($self, $token, $params, $callback) {
    return $self->_alliance_operation($token, $params, $callback, 'private.alliance.contribution_decline', 'alliance_id', 'offer_id');
}
sub alliance_contribution_cancel ($self, $token, $params, $callback) {
    return $self->_alliance_operation($token, $params, $callback, 'private.alliance.contribution_cancel', 'alliance_id', 'offer_id');
}

sub alliance_permission_grant ($self, $token, $params, $callback) {
    return $self->_alliance_operation($token, $params, $callback, 'alliance.permission_grant', 'target_character_id', 'permission');
}
sub alliance_permission_revoke ($self, $token, $params, $callback) {
    return $self->_alliance_operation($token, $params, $callback, 'alliance.permission_revoke', 'target_character_id', 'permission');
}

# Stage a new email or resend the link. The worker rechecks the website password.
sub request_email ($self, $session_token, $params, $callback) {
    croak 'params must be a hash reference' unless ref($params) eq 'HASH';
    croak 'callback must be a code reference' unless ref($callback) eq 'CODE';
    my $session = $self->_session($session_token)
        or return $callback->(_error('Website login required'));
    my ($email, $password) = @$params{qw(email web_password)};
    return $callback->(_error('Invalid email address')) unless Skynet::Mail::Template::valid_address($email);
    return $callback->(_error('Website authentication failed')) unless _valid_password($password);
    return $callback->(_error('Mail service unavailable')) unless $self->{mail};
    my $token = eval { _random_token() };
    return $callback->(_error('Mail service unavailable')) unless defined $token;
    return $self->_request('private.account.request_email', {
        player_id => $session->{player_id}, email => $email, web_password => $password,
        email_token_hash => _token_key($token),
    }, sub ($reply) {
        return $callback->($reply) unless $reply->{ok};
        $reply->{result}{verification_queued} = $self->_send_account_link('verification', $email, $token);
        return $callback->($reply);
    });
}

# Verification itself needs only the one-time email token, not a session.
# No account details or session tokens are returned.
sub verify_email ($self, $params, $callback) {
    croak 'params must be a hash reference' unless ref($params) eq 'HASH';
    croak 'callback must be a code reference' unless ref($callback) eq 'CODE';
    my $key = _token_key($params->{token});
    return $callback->(_error('Invalid or expired verification link')) unless defined $key;
    return $self->_request('private.account.verify_email', { email_token_hash => $key }, $callback);
}

# Always acknowledge a reset request the same way, whether the account,
# verified address or mail sender is available. Do not expose delivery state.
sub request_password_reset ($self, $params, $callback) {
    croak 'params must be a hash reference' unless ref($params) eq 'HASH';
    croak 'callback must be a code reference' unless ref($callback) eq 'CODE';
    my $ack = { ok => 1, result => {} };
    my ($username, $email) = @$params{qw(username email)};
    return $callback->($ack) unless $self->{mail} && _valid_username($username)
        && Skynet::Mail::Template::valid_address($email);
    my $token = eval { _random_token() };
    return $callback->($ack) unless defined $token;
    return $self->_request('private.account.request_password_reset', {
        username => $username, email => $email, reset_token_hash => _token_key($token),
    }, sub ($reply) {
        $callback->($ack);
        if ($reply->{ok} && defined($reply->{result}{email})) {
            $self->_send_account_link('reset', $reply->{result}{email}, $token);
        }
        return;
    });
}

# Consume the token in the worker. Settle session revocation even if the
# browser disconnects or the database request exceeds its caller's timeout.
sub reset_password ($self, $params, $callback) {
    croak 'params must be a hash reference' unless ref($params) eq 'HASH';
    croak 'callback must be a code reference' unless ref($callback) eq 'CODE';
    my $key = _token_key($params->{token});
    return $callback->(_error('Invalid or expired password reset link')) unless defined $key;
    my $password = $params->{web_password};
    return $callback->(_error('New passwords must contain 10-256 characters'))
        unless _valid_password($password, MIN_PASSWORD);
    my $server = $self->{server};
    my $db = $server ? $server->database : undef;
    return $callback->(_error('Database unavailable')) unless $db;
    return $db->request('private.account.reset_password', {
        reset_token_hash => $key, web_password => $password,
    }, sub ($reply) {
        return $callback->($reply) unless $reply->{ok};
        # Account identity is for session revocation only, not the browser.
        return $callback->({ ok => 1, result => {} });
    }, sub ($reply, $confirmed) {
        # We cannot determine the target of an uncertain token-based write.
        # Fail closed rather than leave a possibly reset account signed in.
        return $self->clear_sessions unless $confirmed;
        return unless $reply->{ok};
        my $id = $reply->{result}{player_id};
        return $self->clear_sessions unless defined $id;
        for my $session_key (keys %{ $self->{sessions} }) {
            delete $self->{sessions}{$session_key}
                if $self->{sessions}{$session_key}{player_id} == $id;
        }
    });
}

# Authorize game credential changes using the website session and current password.
# A successful reauthentication replaces the requesting website session token.
sub change_game_credentials ($self, $token, $params, $callback) {
    croak 'params must be a hash reference' unless ref($params) eq 'HASH';
    croak 'callback must be a code reference' unless ref($callback) eq 'CODE';
    my $session = $self->_session($token)
        or return $callback->(_error('Website login required'));
    my ($web_pass, $game_user, $game_pass) =
        @$params{qw(web_password game_username game_password)};
    return $callback->(_error('Invalid account credentials'))
        unless _valid_password($web_pass) && _valid_username($game_user);
    return $callback->(_error('New passwords must contain 10-256 characters'))
        unless _valid_password($game_pass, MIN_PASSWORD);
    return $callback->(_error('Website and game passwords must be different'))
        if $web_pass eq $game_pass;
    my $server = $self->{server}
        or return $callback->(_error('Server unavailable'));
    return $server->change_game_credentials({
        player_id => $session->{player_id}, web_password => $web_pass,
        game_username => $game_user, game_password => $game_pass,
    }, sub ($reply) {
        return $callback->($reply) unless $reply->{ok};
        # Never recreate a session that expired or logged out during the change.
        my $current = $self->_session($token, 0);
        my $new_token;
        if ($current && $current == $session) {
            $self->logout($token);
            $new_token = eval { $self->_issue($session->{player_id}) };
        }
        return $callback->({ %$reply, session_token => $new_token });
    });
}

# End a session without affecting any game connection or other web session.
sub logout ($self, $token) {
    my $key = _token_key($token);
    delete $self->{sessions}{$key} if defined $key;
    return { ok => 1 };
}

# End all website sessions when the server stops.
sub clear_sessions ($self) {
    $self->{sessions} = {};
    return;
}

1;
