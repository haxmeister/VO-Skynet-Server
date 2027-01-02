package Skynet::RPC::Account;

use v5.36;
use parent 'Skynet::RPC::Handler';
use Skynet::Player;
use Skynet::Character;
use Skynet::Appearance;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);

use constant REMOTE_LOGIN_WINDOW => 60;
use constant REMOTE_LOGIN_TOTAL => 60;
use constant REMOTE_LOGIN_NAME => 10;

# Validate the username and password without logging either credential.
sub _credentials ($self, $client, $action, $message) {
    my ($username, $password) = @$message{qw(username password)};
    unless (defined($username) && !ref($username) && $username =~ /\A[A-Za-z0-9_]{3,32}\z/
        && defined($password) && !ref($password) && length($password)) {
        $self->_reply($client, $action, ok => 0,
            error => 'Use a 3-32 character username (letters, numbers, underscore) and a nonempty password');
        return;
    }
    return { username => $username, password => $password };
}

# Register an account and log this connection in immediately.
sub rpc_register ($self, $client, $message) {
    my $action = 'account.register';
    return unless $self->_enabled($client, $action);
    if ($client->authenticated) {
        return $self->_reply($client, $action, ok => 0, error => 'Log out first');
    }
    my $params = $self->_credentials($client, $action, $message) or return;
    $self->_request($client, $action, $params, sub ($target, $result) {
        return $self->_set_identity($target, $result);
    });
}

# Bound remote password hashing work across connections and case variants.
# The overall limit also bounds the number of stored username counters.
sub _allow_remote_login ($self, $username, $now = clock_gettime(CLOCK_MONOTONIC)) {
    my $window = $self->{remote_login_window};
    if (!$window || $now >= $window->{until}) {
        $window = $self->{remote_login_window} = {
            until => $now + REMOTE_LOGIN_WINDOW, total => 0, names => {},
        };
    }
    my $name = lc($username);
    return 0 if $window->{total} >= REMOTE_LOGIN_TOTAL
        || ($window->{names}{$name} // 0) >= REMOTE_LOGIN_NAME;
    ++$window->{total};
    ++$window->{names}{$name};
    return 1;
}

# Authenticate an account and optionally attach the current game character.
sub rpc_login ($self, $client, $message) {
    my $action = 'account.login';
    return unless $self->_enabled($client, $action);
    if ($client->authenticated) {
        return $self->_reply($client, $action, ok => 0, error => 'Log out first');
    }
    my $params = $self->_credentials($client, $action, $message) or return;
    if (exists $message->{character_name}) {
        my $name = $message->{character_name};
        # The game supplies its own name; Skynet does not impose a naming policy.
        unless (defined($name) && !ref($name) && length($name)) {
            return $self->_reply($client, $action, ok => 0, error => 'Missing game character name');
        }
        $params->{character_name} = $name;
    }
    if (exists $message->{vo_character_id}) {
        my $id = $message->{vo_character_id};
        return $self->_reply($client, $action, ok => 0, error => 'Invalid VO character ID')
            unless defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]{0,14}\z/;
        return $self->_reply($client, $action, ok => 0, error => 'Missing game character name')
            unless exists $params->{character_name};
        $params->{vo_character_id} = 0 + $id;
        my %appearance = Skynet::Appearance::fields($message);
        @$params{keys %appearance} = values %appearance;
    }
    unless ($self->{server}->development_accounts) {
        return $self->_reply($client, $action, ok => 0, error => 'VO character ID required')
            unless exists $params->{vo_character_id};
        $params->{require_vo_id} = 1;
        return $self->_reply($client, $action, ok => 0, error => 'Invalid username or password')
            if length($params->{password}) > 256;
        return $self->_reply($client, $action, ok => 0, error => 'Identity request pending')
            if $client->data->{identity_pending};
        return $self->_reply($client, $action, ok => 0, error => 'Too many login attempts; retry later')
            unless $self->_allow_remote_login($params->{username});
        # Never accept this flag from the wire: only the listener decides.
        $params->{managed_only} = 1;
    }
    $self->_request($client, $action, $params, sub ($target, $result) {
        return $self->_set_identity($target, $result);
    });
}

# Install the trusted identity returned by the worker, for registration or login.
sub _set_identity ($self, $target, $result) {
    my $state = $target->data;
    $state->{player} = Skynet::Player->new(%{ $result->{player} });
    $state->{character} = $result->{character}
        ? Skynet::Character->new(%{ $result->{character} }) : undef;
    $state->{game_session} = defined($state->{character}) ? 1 : 0;
    delete $state->{location};
    delete $state->{presence_watch};
    delete $state->{sighting_watch};
    $self->{server}->presence->refresh;
    return {
        player => $target->player->as_hash,
        character => $target->character ? $target->character->as_hash : undef,
        ($state->{game_session} ? (presence_live => 1, sighting_live => 1, sighting_batch => 1) : ()),
    };
}

# Clear only this connection's identity and invalidate pending identity replies.
sub rpc_logout ($self, $client, $message) {
    my $action = 'account.logout';
    return unless $self->_enabled($client, $action);
    delete $client->data->{identity_pending};
    $client->data->{player} = undef;
    $client->data->{character} = undef;
    delete $client->data->{game_session};
    delete $client->data->{location};
    delete $client->data->{presence_watch};
    delete $client->data->{sighting_watch};
    $self->{server}->presence->refresh;
    $self->_reply($client, $action, ok => 1);
}

# Report the current identity without performing a database query.
sub rpc_status ($self, $client, $message) {
    my $action = 'account.status';
    return unless $self->_enabled($client, $action);
    $self->_reply($client, $action, ok => 1,
        player => $client->player ? $client->player->as_hash : undef,
        character => $client->character ? $client->character->as_hash : undef,
    );
}

# List only the logged-in player's characters.
sub rpc_character_list ($self, $client, $message) {
    my $action = 'account.character_list';
    return unless $self->_enabled($client, $action) && $self->_require_player($client, $action);
    $self->_request($client, $action, { player_id => $client->player->id },
        sub ($target, $result) { return $result });
}

# Select a character owned by this connection's player without affecting other sessions.
sub rpc_character_select ($self, $client, $message) {
    my $action = 'account.character_select';
    return unless $self->_enabled($client, $action) && $self->_require_player($client, $action);
    if ($client->data->{game_session}) {
        return $self->_reply($client, $action, ok => 0, error => 'Game character is selected at login');
    }
    my $id = $message->{character_id};
    unless (defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]{0,14}\z/) {
        return $self->_reply($client, $action, ok => 0, error => 'Invalid character ID');
    }
    $self->_request($client, $action, {
        player_id => $client->player->id, character_id => 0 + $id,
    }, sub ($target, $result) {
        $target->data->{character} = Skynet::Character->new(%$result);
        delete $target->data->{location};
        return { character => $target->character->as_hash };
    });
}

1;
