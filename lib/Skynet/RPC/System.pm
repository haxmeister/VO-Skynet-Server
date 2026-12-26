package Skynet::RPC::System;

use v5.36;

# Create the handler object for basic server operations.
sub new ($class) {
    return bless {}, $class;
}

# Reply to a ping from any connection, including one that has not logged in.
sub rpc_ping ($self, $client, $message) {
    $client->send_message({ action => 'system.pong' });
    return;
}

1;
