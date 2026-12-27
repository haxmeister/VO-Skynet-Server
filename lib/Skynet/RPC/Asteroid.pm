package Skynet::RPC::Asteroid;

use v5.36;
use parent 'Skynet::RPC::Handler';
use Scalar::Util qw(weaken);

# Search visible asteroid data through the worker; public data needs no login.
sub rpc_search ($self, $client, $message) {
    $self->_public_request($client, 'asteroid.search', $message,
        qw(system sector ore minimum offset group_by scope));
}

# Return all recorded ore statistics for one sector, system, or the universe.
sub rpc_summary ($self, $client, $message) {
    $self->_public_request($client, 'asteroid.summary', $message, qw(system sector scope));
}

# Forward supported fields and trusted character identity; fail closed on identity changes.
sub _public_request ($self, $client, $action, $message, @fields) {
    my %params = map { $_ => $message->{$_} }
        grep { exists $message->{$_} } @fields;
    my ($player, $character, $alliance);
    if (defined($params{scope}) && !ref($params{scope}) && $params{scope} eq 'visible'
        && $self->{server}->development_accounts && $client->authenticated && $client->character
        && !$client->data->{identity_pending}) {
        $alliance = $self->{server}->alliance_id($client);
        if (defined $alliance) {
            ($player, $character) = ($client->player, $client->character);
            @params{qw(player_id character_id)} = ($player->id, $character->id);
        }
    }
    my $target = $client;
    weaken($target);
    $self->{server}->database->request($action, \%params, sub ($reply) {
        return unless $target && !$target->is_closed;
        if ($reply->{ok} && $reply->{result}{scope} eq 'visible') {
            my $current = $self->{server}->alliance_id($target);
            return $self->_reply($target, $action, ok => 0, error => 'Identity or alliance changed; retry')
                unless $player && $character && $target->player && $target->character
                    && $target->player == $player && $target->character == $character
                    && !$target->data->{identity_pending} && defined($current)
                    && $current == $alliance && $current == $reply->{result}{alliance_id};
        }
        $self->_reply($target, $action, ok => $reply->{ok},
            $reply->{ok} ? %{ $reply->{result} } : (error => $reply->{error}));
    });
}

1;
