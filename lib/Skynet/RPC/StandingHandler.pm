package Skynet::RPC::StandingHandler;

use v5.36;
use parent 'Skynet::RPC::Handler';
use Scalar::Util qw(weaken);
use Skynet::Protocol;

# The supplied display name is never an identity or a lookup key.
sub _valid_name ($name) {
    return defined($name) && !ref($name) && $name =~ /\S/ && length($name) <= 256
        && $name !~ /[\p{Cc}\p{Zl}\p{Zp}]/;
}

sub _valid_vo_id ($id) {
    return defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]{0,14}\z/;
}

# Use the selected identity for worker checks; never trust caller-supplied alliance or editor IDs.
sub _perform ($self, $client, $action, $message) {
    return unless $self->_enabled($client, $action) && $self->_require_player($client, $action);
    my $server = $self->{server};
    my $character = $client->character;
    my $alliance = $server->alliance_id($client);
    $client->data->{standing_watch} = 1 if $character;
    return $self->_reply($client, $action, ok => 0, error => 'Confirmed alliance membership required')
        unless $character && defined $alliance;
    my %params = (player_id => $client->player->id, character_id => $character->id, alliance_id => $alliance);
    if ($action eq 'standing.list') {
        if (exists $message->{after} || exists $message->{revision}) {
            return $self->_reply($client, $action, ok => 0, error => 'Invalid standing continuation')
                unless _valid_vo_id($message->{after}) && defined($message->{revision})
                    && !ref($message->{revision}) && $message->{revision} =~ /\A[0-9]{1,15}\z/;
            @params{qw(after revision)} = (0 + $message->{after}, 0 + $message->{revision});
        }
    }
    else {
        return $self->_reply($client, $action, ok => 0, error => 'Invalid VO character ID')
            unless _valid_vo_id($message->{vo_character_id});
        $params{vo_character_id} = 0 + $message->{vo_character_id};
        if ($action eq 'standing.set' || $action eq 'warranty.grant') {
            return $self->_reply($client, $action, ok => 0, error => 'Character name required (up to 256 characters)')
                unless _valid_name($message->{name});
            $params{name} = $message->{name};
        }
    }
    if ($action eq 'standing.set') {
        my $standing = $message->{standing};
        my $note = exists($message->{note}) ? $message->{note} : '';
        return $self->_reply($client, $action, ok => 0, error => 'Standing must be ally, neutral or kos')
            unless defined($standing) && !ref($standing) && $standing =~ /\A(?:ally|neutral|kos)\z/;
        return $self->_reply($client, $action, ok => 0, error => 'Note must be plain text up to 512 characters')
            unless defined($note) && !ref($note) && length($note) <= 512 && $note !~ /[\p{Cc}\p{Zl}\p{Zp}]/;
        @params{qw(standing note)} = ($standing, $note);
    }
    if ($action eq 'warranty.grant') {
        my $duration = $message->{duration_seconds};
        return $self->_reply($client, $action, ok => 0, error => 'Warranty duration must be a positive integer in seconds (maximum 315360000)')
            unless defined($duration) && !ref($duration) && $duration =~ /\A[1-9][0-9]{0,8}\z/
                && $duration <= Skynet::Protocol::MAX_WARRANTY_SECONDS;
        $params{duration_seconds} = 0 + $duration;
    }
    my $write = $action =~ /\A(?:standing\.(?:set|remove)|warranty\.(?:grant|revoke))\z/;
    my $settled;
    if ($write) {
        weaken($server);
        $settled = sub ($reply, $confirmed) {
            return unless $server;
            unless ($confirmed) {
                $server->broadcast({ action => 'standing.invalidated' }, alliance => $alliance);
                return;
            }
            return unless $reply->{ok};
            my %event = %{ $reply->{result} };
            my $ids = delete $event{character_ids};
            $server->broadcast({ action => 'standing.changed', %event },
                alliance => $event{alliance_id}, character_ids => $ids);
        };
    }
    $self->_request($client, $action, \%params, sub ($target, $result) {
        # The worker checked the old identity; a membership change may now be in flight.
        my $current = $self->{server}->alliance_id($target);
        return { ok => 0, error => $action eq 'warranty.grant'
            ? 'Alliance changed; check warranty before retrying' : 'Alliance changed; retry' }
            unless defined($current) && $current == $alliance;
        return { alliance_id => $alliance, revision => $result->{revision} } if $write;
        return { ok => 0, error => 'Standing response too large' }
            if length(Skynet::Protocol::encode({ action => $action . '_result', ok => 1, %$result })) > Skynet::Protocol::MAX_FRAME;
        return $result;
    }, $settled);
}

1;
