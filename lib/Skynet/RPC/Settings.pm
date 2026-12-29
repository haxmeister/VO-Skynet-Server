package Skynet::RPC::Settings;

use v5.36;
use parent 'Skynet::RPC::Handler';

# The game can read its own settings only. Writes are made on the website.
sub rpc_get ($self, $client, $message) {
    my $action = 'settings.get';
    my $character = $self->_require_game($client, $action) or return;
    return $self->_reply($client, $action, ok => 0, error => 'Unexpected settings field')
        if grep { $_ ne 'action' } keys %$message;
    $self->_request($client, $action, {
        player_id => $client->player->id, character_id => $character->id,
    }, sub ($target, $result) { return $result });
}

1;
