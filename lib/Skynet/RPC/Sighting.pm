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

# Both legacy and batch requests use exactly the same grant checks.
sub rpc_report ($self, $client, $message) {
    return $self->_report($client, $message, 'sighting.report', [$message], 0);
}

sub rpc_report_batch ($self, $client, $message) {
    my $players = $message->{players};
    return $self->_report($client, $message, 'sighting.report_batch', $players, 1);
}

sub _report ($self, $client, $message, $action, $players, $batch) {
    my $observer = $self->_require_game($client, $action) or return;
    return $self->_reply($client, $action, ok => 0, error => 'Sighting access change pending')
        if $self->{server}->sighting_access_pending($client);
    return $self->_reply($client, $action, ok => 0, error => 'Use 1 to 64 observed players')
        unless ref($players) eq 'ARRAY' && @$players >= 1 && @$players <= 64;
    my $sector = $message->{sector};
    my $location = $client->data->{location} // {};
    my $current = $location->{sector};
    return $self->_reply($client, $action, ok => 0, error => 'Report the current sector first')
        unless defined($current) && defined($sector) && !ref($sector)
            && $sector =~ /\A[1-9][0-9]{0,9}\z/ && $sector == $current;
    my (@events, %seen);
    my $reported_at = time;
    for my $player (@$players) {
        return $self->_reply($client, $action, ok => 0, error => 'Invalid observed player')
            unless ref($player) eq 'HASH';
        my ($name, $vo_id) = @$player{qw(name vo_character_id)};
        return $self->_reply($client, $action, ok => 0, error => 'Invalid observed VO character ID')
            if ($batch || exists($player->{vo_character_id}))
                && (!defined($vo_id) || ref($vo_id) || $vo_id !~ /\A[1-9][0-9]{0,14}\z/);
        return $self->_reply($client, $action, ok => 0, error => 'Observed character name required')
            unless defined($name) && !ref($name) && $name =~ /\S/ && length($name) <= 256
                && $name !~ /[\p{Cc}\p{Zl}\p{Zp}]/;
        return $self->_reply($client, $action, ok => 0, error => 'Duplicate observed VO character ID')
            if defined($vo_id) && $seen{$vo_id}++;
        my $event = {
            action => 'sighting.reported', name => $name, sector => 0 + $current,
            sector_name => Skynet::Sector::label($current),
            observer => $observer->display_identity,
            (defined($vo_id) ? (vo_character_id => 0 + $vo_id) : ()),
            (defined($location->{sector_faction_id}) ? (sector_faction_id => $location->{sector_faction_id}) : ()),
            reported_at => $reported_at,
        };
        # Portable, optional display fields about the observed player.
        my ($faction, $tag) = @$player{qw(faction_id guild_tag)};
        $event->{faction_id} = 0 + $faction if defined($faction) && !ref($faction) && $faction =~ /\A[123]\z/;
        $event->{guild_tag} = $tag if defined($tag) && !ref($tag) && length($tag) <= 32
            && $tag !~ /[\p{Cc}\p{Zl}\p{Zp}\[\]]/;
        push @events, $event;
    }
    $self->_alliance_request($client, $action, 'sighting_report', 'sighting_receive',
        sub ($target, $authorized) {
            return { ok => 0, error => 'Sighting access change pending' }
                if $self->{server}->sighting_access_pending($target);
            # Do not publish an old location after the observer jumps or
            # after a delayed authorization has consumed the lease.
            return { ok => 0, error => 'Sighting no longer current' }
                unless ($target->data->{location}{sector} // 0) == $current && time - $reported_at < 30;
            for my $event (@events) {
                $event->{alliance_id} = $authorized->{alliance_id};
                return { ok => 0, error => 'Sighting message too large' }
                    if length(Skynet::Protocol::encode($event)) > Skynet::Protocol::MAX_FRAME;
            }
            # Preserve the existing event format for all authorized older
            # game and desktop clients; batch authorization is done once.
            for my $event (@events) {
                $self->{server}->broadcast($event, alliance => $event->{alliance_id},
                    character_ids => $authorized->{character_ids});
            }
            return { ok => 1 };
        });
}

1;
