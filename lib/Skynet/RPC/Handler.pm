package Skynet::RPC::Handler;

use v5.36;
use Scalar::Util qw(weaken);

# Create an RPC handler with a weak reference to the server.
sub new ($class, %option) {
    my $self = bless { server => $option{server} }, $class;
    weaken($self->{server});
    return $self;
}

# Send a result or a validation error using the matching response action.
sub _reply ($self, $client, $action, %reply) {
    $client->send_message({ action => $action . '_result', %reply });
}

# Keep development registration local. Other operations use the existing identity checks.
sub _enabled ($self, $client, $action) {
    my $server = $self->{server};
    if ($action eq 'account.register' && !$server->development_accounts) {
        $self->_reply($client, $action, ok => 0, error => 'Development accounts require a loopback listener');
        return 0;
    }
    # Allow logout and status, but do not submit new privileged work
    # for a player while their game credentials are being changed.
    my $player = $client->player;
    if ($player && $server->credential_change_pending($player->id)
        && $action ne 'account.logout' && $action ne 'account.status') {
        $self->_reply($client, $action, ok => 0, error => 'Game credentials are being changed; retry');
        return 0;
    }
    my $character = $player ? $client->character : undef;
    if ($character && $server->character_retirement_pending($character->id)
        && $action ne 'account.logout' && $action ne 'account.status') {
        $self->_reply($client, $action, ok => 0, error => 'Character retirement change pending; retry');
        return 0;
    }
    return 1;
}

# Require login for operations that act on a player's characters.
sub _require_player ($self, $client, $action) {
    return 1 if $client->authenticated;
    $self->_reply($client, $action, ok => 0, error => 'Login required');
    return 0;
}

# Require a selected game character, rather than a desktop session.
sub _require_game ($self, $client, $action) {
    return unless $self->_enabled($client, $action) && $self->_require_player($client, $action);
    my $character = $client->character;
    unless ($character && $client->data->{game_session}) {
        $self->_reply($client, $action, ok => 0, error => 'Game login required');
        return;
    }
    return $character;
}

# Check current alliance permission in the worker before returning or broadcasting private data.
sub _alliance_request ($self, $client, $action, $permission, $receive, $success) {
    return unless $self->_enabled($client, $action) && $self->_require_player($client, $action);
    my $server = $self->{server};
    my ($player, $character) = ($client->player, $client->character);
    my $alliance = $server->alliance_id($client);
    return $self->_reply($client, $action, ok => 0, error => 'Confirmed alliance membership required')
        unless $character && defined $alliance;
    return $self->_reply($client, $action, ok => 0, error => 'Identity request pending')
        if $client->data->{identity_pending};
    my %params = (player_id => $player->id, character_id => $character->id,
        alliance_id => $alliance, permission => $permission);
    $params{receive_permission} = $receive if defined $receive;
    my $target = $client;
    weaken($target);
    weaken($server);
    $server->database->request('alliance.authorize', \%params, sub ($reply) {
        return unless $server && $target && !$target->is_closed;
        my $current = $server->alliance_id($target);
        return $self->_reply($target, $action, ok => 0, error => 'Identity or alliance changed; retry')
            unless $target->player && $target->player == $player
                && $target->character && $target->character == $character
                && !$target->data->{identity_pending} && defined($current) && $current == $alliance;
        return $self->_reply($target, $action, ok => 0, error => $reply->{error}) unless $reply->{ok};
        my $result = $success->($target, $reply->{result});
        $self->_reply($target, $action, %$result) unless $target->is_closed;
    });
}

# Submit an identity-scoped operation and discard replies invalidated by logout or disconnect.
sub _request ($self, $client, $action, $params, $success, $settled = undef) {
    my $state = $client->data;
    if ($state->{identity_pending}) {
        $self->_reply($client, $action, ok => 0, error => 'Identity request pending');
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
    }, $settled);
}

1;
