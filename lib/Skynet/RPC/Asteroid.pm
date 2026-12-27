package Skynet::RPC::Asteroid;

use v5.36;
use parent 'Skynet::RPC::Handler';
use Scalar::Util qw(weaken);

# Search public asteroid data through the worker without requiring a login.
sub rpc_search ($self, $client, $message) {
    my %params = map { $_ => $message->{$_} }
        grep { exists $message->{$_} } qw(system sector ore minimum offset group_by);
    my $target = $client;
    weaken($target);
    $self->{server}->database->request('asteroid.search', \%params, sub ($reply) {
        return unless $target && !$target->is_closed;
        $self->_reply($target, 'asteroid.search', ok => $reply->{ok},
            $reply->{ok} ? %{ $reply->{result} } : (error => $reply->{error}));
    });
}

1;
