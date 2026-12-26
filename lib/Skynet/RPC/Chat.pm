package Skynet::RPC::Chat;

use v5.36;
use parent 'Skynet::RPC::Handler';
use Skynet::Protocol;

# Relay a single live chat message as the selected character, not a claimed sender.
sub rpc_send ($self, $client, $message) {
    my $action = 'chat.send';
    return unless $self->_enabled($client, $action) && $self->_require_player($client, $action);
    my $character = $client->character;
    return $self->_reply($client, $action, ok => 0, error => 'Select a character first')
        unless $character;
    my ($channel, $text) = @$message{qw(channel text)};
    return $self->_reply($client, $action, ok => 0, error => 'Invalid chat channel')
        unless defined($channel) && !ref($channel) && $channel =~ /\A(?:public|alliance)\z/;
    return $self->_reply($client, $action, ok => 0, error => 'Chat must be 1-512 characters on one line')
        unless defined($text) && !ref($text) && $text =~ /\S/ && length($text) <= 512
            && $text !~ /[\p{Cc}\p{Zl}\p{Zp}]/;

    my $server = $self->{server};
    my %filter = (require_character => 1);
    my $event = {
        action => 'chat.message', channel => $channel, text => $text,
        sender => { id => $character->id, name => $character->name },
    };
    if ($channel eq 'alliance') {
        my $alliance_id = $server->alliance_id($client);
        return $self->_reply($client, $action, ok => 0, error => 'Confirmed alliance membership required')
            unless defined $alliance_id;
        $filter{alliance} = $event->{alliance_id} = $alliance_id;
    }
    return $self->_reply($client, $action, ok => 0, error => 'Chat message too large')
        if length(Skynet::Protocol::encode($event)) > Skynet::Protocol::MAX_FRAME;

    $server->broadcast($event, %filter);
    $self->_reply($client, $action, ok => 1) unless $client->is_closed;
}

1;
