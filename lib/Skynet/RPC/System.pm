package Skynet::RPC::System;

use v5.36;
use Scalar::Util qw(weaken);

# Create the handler object for basic server operations.
sub new ($class, %option) {
    my $self = bless { server => $option{server} }, $class;
    weaken($self->{server});
    return $self;
}

# Reply to a ping from any connection, including one that has not logged in.
sub rpc_ping ($self, $client, $message) {
    $client->send_message({ action => 'system.pong' });
    return;
}

# Test the worker through the same asynchronous API used by future queries.
sub rpc_database_ping ($self, $client, $message) {
    return $client->send_message({ action => 'system.database_pong', ok => 0,
        error => 'Development diagnostics require a loopback listener' })
        unless $self->{server}->development_accounts;
    my $database = $self->{server}->database or return;
    my $target = $client;
    weaken($target);
    $database->request('system.ping', {}, sub ($reply) {
        # The requesting connection may have closed before the response arrived.
        return unless $target && !$target->is_closed;
        $target->send_message({
            action => 'system.database_pong',
            ok => $reply->{ok},
            ($reply->{ok} ? () : (error => $reply->{error})),
        });
    });
}

# Read the persistent development counter without changing it.
sub rpc_counter_read ($self, $client, $message) {
    $self->_counter_request($client, 'system.counter_read');
}

# Increment the development counter by one, then return its value.
sub rpc_counter_increment ($self, $client, $message) {
    $self->_counter_request($client, 'system.counter_increment');
}

# Send a fixed counter operation to the worker and reply to its requester.
sub _counter_request ($self, $client, $operation) {
    return $client->send_message({ action => $operation . '_result', ok => 0,
        error => 'Development diagnostics require a loopback listener' })
        unless $self->{server}->development_accounts;
    my $database = $self->{server}->database or return;
    my $target = $client;
    weaken($target);
    $database->request($operation, {}, sub ($reply) {
        # A disconnected client has no recipient for this response.
        return unless $target && !$target->is_closed;
        $target->send_message({
            action => $operation . '_result',
            ok => $reply->{ok},
            ($reply->{ok}
                ? (value => $reply->{result}{value})
                : (error => $reply->{error})),
        });
    });
}

1;
