package Skynet::RPC::Sighting;

use v5.36;
use parent 'Skynet::RPC::Handler';
use Skynet::Sector;
use Skynet::Protocol;

# Report an observed game character in the reporter's current sector to authorized alliance members.
sub rpc_report ($self, $client, $message) {
    my $action = 'sighting.report';
    my $observer = $self->_require_game($client, $action) or return;
    my ($name, $sector) = @$message{qw(name sector)};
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
        observer => { id => $observer->id, name => $observer->name },
        reported_at => time,
    };
    $self->_alliance_request($client, $action, 'sighting_report', 'sighting_receive',
        sub ($target, $authorized) {
            $event->{alliance_id} = $authorized->{alliance_id};
            return { ok => 0, error => 'Sighting message too large' }
                if length(Skynet::Protocol::encode($event)) > Skynet::Protocol::MAX_FRAME;
            $self->{server}->broadcast($event, alliance => $event->{alliance_id},
                character_ids => $authorized->{character_ids});
            return { ok => 1 };
        });
}

1;
