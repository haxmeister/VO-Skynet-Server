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

1;
