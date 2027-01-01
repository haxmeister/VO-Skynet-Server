package Skynet::Presence;

use v5.36;
use Scalar::Util qw(weaken);
use JSON::PP;
use Skynet::Protocol;

my $canonical = JSON::PP->new->canonical->utf8;

# Keep only authorized subscriptions and one live roster per watched alliance.
# All location changes and event delivery happen on the server's event loop.
sub new ($class, %option) {
    my $self = bless { server => $option{server}, rosters => {}, access_pending => {} }, $class;
    weaken($self->{server});
    return $self;
}

sub _clients ($self) { $self->{server}->_presence_connections }

# Replace the watch on every subscribe attempt. Even an unallied or denied
# viewer can receive a data-free invalidation when granted access later.
sub watch ($self, $client) {
    my $watch = { character => $client->character };
    $client->data->{presence_watch} = $watch;
    return $watch;
}

sub access_pending ($self, $client) {
    my $character = $client->character or return 0;
    my $alliance = $character->alliance_id;
    return defined($alliance)
        && ($self->{access_pending}{$character->id} // 0) == $alliance;
}

sub _eligible ($self, $client, $watch) {
    return unless !$client->is_closed && $client->authenticated
        && $client->data->{game_session}
        && $client->data->{presence_watch}
        && $client->data->{presence_watch} == $watch
        && $client->character && $client->character == $watch->{character}
        && !$self->access_pending($client);
    my $alliance = $self->{server}->alliance_id($client);
    return unless defined($alliance) && defined($watch->{alliance}) && $alliance == $watch->{alliance};
    return $alliance;
}

sub _send ($self, $client, $message) {
    eval { $client->send_message($message); 1 }
        or $client->close;
}

# Invalidate before a write, not only after its reply. The replacement watch
# also prevents a previously queued authorization from installing a grant.
sub _invalidate ($self, $client, $retry) {
    my $watch = $client->data->{presence_watch} or return;
    return if $client->is_closed || !$client->character || $client->character != $watch->{character};
    $self->watch($client);
    $retry = 0 if $self->access_pending($client);
    $self->_send($client, { action => 'presence.invalidated', retry => $retry ? 1 : 0 });
}

sub invalidate_character ($self, $id, $retry) {
    for my $client ($self->_clients) {
        next if $client->is_closed;
        my $character = $client->character or next;
        $self->_invalidate($client, $retry) if $character->id == $id;
    }
}

sub invalidate_player ($self, $id, $retry) {
    for my $client ($self->_clients) {
        next if $client->is_closed;
        my $player = $client->player or next;
        $self->_invalidate($client, $retry) if $player->id == $id;
    }
}

# Pause only the target's presence-read grant, without changing membership
# or the location other authorized alliance members see.
sub begin_access_change ($self, $id, $alliance) {
    return 0 if exists $self->{access_pending}{$id};
    $self->{access_pending}{$id} = $alliance;
    for my $client ($self->_clients) {
        next if $client->is_closed;
        my $character = $client->character or next;
        next unless $character->id == $id && defined($character->alliance_id)
            && $character->alliance_id == $alliance;
        $self->_invalidate($client, 0);
    }
    $self->refresh;
    return 1;
}

sub finish_access_change ($self, $id) {
    my $alliance = delete $self->{access_pending}{$id};
    return unless defined $alliance;
    for my $client ($self->_clients) {
        next if $client->is_closed;
        my $character = $client->character or next;
        next unless $character->id == $id && defined($character->alliance_id)
            && $character->alliance_id == $alliance;
        $self->_invalidate($client, 1);
    }
    $self->refresh;
}

sub _rows ($self, $alliance) {
    return { map { $_->{id} => $_ } @{ $self->{server}->alliance_presence($alliance) } };
}

# Called only after the worker authorizes presence_read. The snapshot and
# revision are installed before returning to the RPC handler to send its reply.
sub subscribe ($self, $client, $watch, $alliance) {
    my $current = $self->{server}->alliance_id($client);
    return { ok => 0, error => 'Presence access changed; retry' }
        unless defined($current) && $current == $alliance && !$self->access_pending($client)
            && $client->data->{presence_watch} && $client->data->{presence_watch} == $watch;
    $self->refresh;
    return { ok => 0, error => 'Presence access changed; retry' } if $client->is_closed
        || !$client->data->{presence_watch} || $client->data->{presence_watch} != $watch;
    my $roster = $self->{rosters}{$alliance} // { rows => $self->_rows($alliance), revision => 0 };
    my @rows = sort { lc($a->{name}) cmp lc($b->{name}) || $a->{id} <=> $b->{id} } values %{ $roster->{rows} };
    my $result = { ok => 1, alliance_id => $alliance, revision => $roster->{revision}, characters => \@rows };
    return { ok => 0, error => 'Presence result too large' }
        if length(Skynet::Protocol::encode({ action => 'presence.subscribe_result', %$result })) > Skynet::Protocol::MAX_FRAME;
    $self->{rosters}{$alliance} = $roster;
    $watch->{alliance} = $alliance;
    return $result;
}

# Send one delta per changed effective character (including duplicate-session
# fallback). A slow/broken recipient may close synchronously; recompute after
# the current batch instead of recursively delivering out-of-order revisions.
sub refresh ($self) {
    if ($self->{refreshing}) { $self->{dirty} = 1; return }
    local $self->{refreshing} = 1;
    do {
        $self->{dirty} = 0;
        my %groups;
        for my $client ($self->_clients) {
            next if $client->is_closed;
            my $watch = $client->data->{presence_watch} or next;
            my $alliance = $self->_eligible($client, $watch);
            push @{ $groups{$alliance} }, [$client, $watch] if defined $alliance;
        }
        delete $self->{rosters}{$_} for grep { !exists $groups{$_} } keys %{ $self->{rosters} };
        for my $alliance (keys %groups) {
            my $roster = $self->{rosters}{$alliance} or next;
            my $old = $roster->{rows};
            my $new = $self->_rows($alliance);
            $roster->{rows} = $new;
            my %ids = map { $_ => 1 } (keys %$old, keys %$new);
            for my $id (sort { $a <=> $b } keys %ids) {
                next if exists($old->{$id}) && exists($new->{$id})
                    && $canonical->encode($old->{$id}) eq $canonical->encode($new->{$id});
                my $event = { action => 'presence.changed', alliance_id => 0 + $alliance,
                    revision => ++$roster->{revision}, character_id => 0 + $id, character => $new->{$id} };
                my $too_large = length(Skynet::Protocol::encode($event)) > Skynet::Protocol::MAX_FRAME;
                for my $recipient (@{ $groups{$alliance} }) {
                    my ($client, $watch) = @$recipient;
                    next unless defined $self->_eligible($client, $watch);
                    if ($too_large) {
                        $self->_invalidate($client, 0);
                        $self->{dirty} = 1;
                    }
                    else { $self->_send($client, $event) }
                }
            }
        }
    } while ($self->{dirty});
}

1;
