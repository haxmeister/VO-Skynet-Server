package Skynet::RPC::Sighting;

use v5.36;
use parent 'Skynet::RPC::Handler';
use Skynet::Sector;
use Skynet::Protocol;
use Scalar::Util qw(weaken);

# A game client can learn both independent grants in one request and receive
# invalidations even when it currently has neither grant (or no alliance).
sub rpc_access ($self, $client, $message) {
    my $action = 'sighting.access';
    my $character = $self->_require_game($client, $action) or return;
    my $server = $self->{server};
    my $watch = $client->data->{sighting_watch} = {};
    return $self->_reply($client, $action, ok => 0, error => 'Sighting access change pending')
        if $server->sighting_access_pending($client) || $client->data->{identity_pending};
    my $player = $client->player;
    my $target = $client;
    weaken($target);
    weaken($server);
    $server->database->request('alliance.sighting_access', {
        player_id => $player->id, character_id => $character->id,
    }, sub ($reply) {
        return unless $server && $target && !$target->is_closed;
        return $self->_reply($target, $action, ok => 0, error => 'Sighting access changed; retry')
            unless $target->character && $target->character == $character
                && $target->player && $target->player == $player
                && !$target->data->{identity_pending}
                && $target->data->{sighting_watch} && $target->data->{sighting_watch} == $watch
                && !$server->sighting_access_pending($target);
        return $self->_reply($target, $action, ok => 0, error => $reply->{error}) unless $reply->{ok};
        my $current = $server->alliance_id($target);
        my $access = $reply->{result};
        return $self->_reply($target, $action, ok => 0, error => 'Sighting access changed; retry')
            unless ($current // 0) == ($access->{alliance_id} // 0);
        $self->_reply($target, $action, ok => 1, %$access);
    });
}

# Report an observed game character in the reporter's current sector to authorized alliance members.
sub rpc_report ($self, $client, $message) {
    my $action = 'sighting.report';
    my $observer = $self->_require_game($client, $action) or return;
    return $self->_reply($client, $action, ok => 0, error => 'Sighting access change pending')
        if $self->{server}->sighting_access_pending($client);
    my ($name, $sector) = @$message{qw(name sector)};
    my $vo_id = $message->{vo_character_id};
    return $self->_reply($client, $action, ok => 0, error => 'Invalid observed VO character ID')
        if exists($message->{vo_character_id}) && (!defined($vo_id) || ref($vo_id) || $vo_id !~ /\A[1-9][0-9]{0,14}\z/);
    return $self->_reply($client, $action, ok => 0, error => 'Observed character name required')
        unless defined($name) && !ref($name) && $name =~ /\S/ && length($name) <= 256
            && $name !~ /[\p{Cc}\p{Zl}\p{Zp}]/;
    my $current = $client->data->{location}{sector};
    return $self->_reply($client, $action, ok => 0, error => 'Report the current sector first')
        unless defined($current) && defined($sector) && !ref($sector)
            && $sector =~ /\A[1-9][0-9]{0,9}\z/ && $sector == $current;
    my $event = {
        action => 'sighting.reported', name => $name, sector => 0 + $current,
        sector_name => Skynet::Sector::label($current),
        observer => $observer->display_identity,
        (defined($vo_id) ? (vo_character_id => 0 + $vo_id) : ()),
        reported_at => time,
    };
    $self->_alliance_request($client, $action, 'sighting_report', 'sighting_receive',
        sub ($target, $authorized) {
            return { ok => 0, error => 'Sighting access change pending' }
                if $self->{server}->sighting_access_pending($target);
            $event->{alliance_id} = $authorized->{alliance_id};
            return { ok => 0, error => 'Sighting message too large' }
                if length(Skynet::Protocol::encode($event)) > Skynet::Protocol::MAX_FRAME;
            $self->{server}->broadcast($event, alliance => $event->{alliance_id},
                character_ids => $authorized->{character_ids});
            return { ok => 1 };
        });
}

1;
