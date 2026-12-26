package Skynet::RPC::Account;

use v5.36;
use Scalar::Util qw(weaken);
use Skynet::Player;
use Skynet::Character;

# Create the handler for account login and character selection.
sub new ($class, %option) {
    my $self = bless { server => $option{server} }, $class;
    weaken($self->{server});
    return $self;
}

# Send a result or a validation error using the matching response action.
sub _reply ($self, $client, $action, %reply) {
    $client->send_message({ action => $action . '_result', %reply });
}

# Reject account operations outside the loopback development listener.
sub _enabled ($self, $client, $action) {
    return 1 if $self->{server}->development_accounts;
    $self->_reply($client, $action, ok => 0, error => 'Development accounts require a loopback listener');
    return 0;
}

# Require login for operations that act on a player's characters.
sub _require_player ($self, $client, $action) {
    return 1 if $client->authenticated;
    $self->_reply($client, $action, ok => 0, error => 'Login required');
    return 0;
}

# Validate the username and password without logging either credential.
sub _credentials ($self, $client, $action, $message) {
    my ($username, $password) = @$message{qw(username password)};
    unless (defined($username) && !ref($username) && $username =~ /\A[A-Za-z0-9_]{3,32}\z/
        && defined($password) && !ref($password) && length($password) >= 15 && length($password) <= 128) {
        $self->_reply($client, $action, ok => 0,
            error => 'Use a 3-32 character username (letters, numbers, underscore) and a 15-128 character password');
        return;
    }
    return { username => $username, password => $password };
}

# Submit an identity operation and discard replies invalidated by logout or disconnect.
sub _request ($self, $client, $action, $params, $success) {
    my $state = $client->data;
    if ($state->{identity_pending}) {
        $self->_reply($client, $action, ok => 0, error => 'Account request pending');
        return;
    }

    my $token = ++$state->{identity_sequence};
    $state->{identity_pending} = $token;
    my $target = $client;
    weaken($target);
    $self->{server}->database->request($action, $params, sub ($reply) {
        return unless $target && !$target->is_closed;
        my $state = $target->data;
        return unless ($state->{identity_pending} // 0) == $token;
        delete $state->{identity_pending};

        if ($reply->{ok}) {
            my $result = $success->($target, $reply->{result});
            $self->_reply($target, $action, ok => 1, %$result);
        }
        else {
            $self->_reply($target, $action, ok => 0, error => $reply->{error});
        }
    });
}

# Create an account without changing the connection's login state.
sub rpc_register ($self, $client, $message) {
    my $action = 'account.register';
    return unless $self->_enabled($client, $action);
    if ($client->authenticated) {
        return $self->_reply($client, $action, ok => 0, error => 'Log out first');
    }
    my $params = $self->_credentials($client, $action, $message) or return;
    $self->_request($client, $action, $params, sub ($target, $result) { return {} });
}

# Authenticate credentials and associate the player with this connection.
sub rpc_login ($self, $client, $message) {
    my $action = 'account.login';
    return unless $self->_enabled($client, $action);
    if ($client->authenticated) {
        return $self->_reply($client, $action, ok => 0, error => 'Log out first');
    }
    my $params = $self->_credentials($client, $action, $message) or return;
    $self->_request($client, $action, $params, sub ($target, $result) {
        $target->data->{player} = Skynet::Player->new(%$result);
        $target->data->{character} = undef;
        return { player => $target->player->as_hash };
    });
}

# Clear only this connection's identity and invalidate pending identity replies.
sub rpc_logout ($self, $client, $message) {
    my $action = 'account.logout';
    return unless $self->_enabled($client, $action);
    delete $client->data->{identity_pending};
    $client->data->{player} = undef;
    $client->data->{character} = undef;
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

# Create an unverified development character on the logged-in player's account.
sub rpc_character_create ($self, $client, $message) {
    my $action = 'account.character_create';
    return unless $self->_enabled($client, $action) && $self->_require_player($client, $action);
    my $name = $message->{name};
    unless (defined($name) && !ref($name) && length($name) <= 32
        && $name =~ /\A[A-Za-z0-9](?:[A-Za-z0-9 _.\-]*[A-Za-z0-9])?\z/) {
        return $self->_reply($client, $action, ok => 0, error => 'Invalid character name');
    }
    $self->_request($client, $action, { player_id => $client->player->id, name => $name },
        sub ($target, $result) { return { character => $result } });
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
    my $id = $message->{character_id};
    unless (defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]{0,14}\z/) {
        return $self->_reply($client, $action, ok => 0, error => 'Invalid character ID');
    }
    $self->_request($client, $action, {
        player_id => $client->player->id, character_id => 0 + $id,
    }, sub ($target, $result) {
        $target->data->{character} = Skynet::Character->new(%$result);
        return { character => $target->character->as_hash };
    });
}

1;
