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

# Reject development identity operations outside the loopback development listener.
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
