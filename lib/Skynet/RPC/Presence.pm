package Skynet::RPC::Presence;

use v5.36;
use parent 'Skynet::RPC::Handler';
use Skynet::Sector;
use Skynet::Protocol;

# Record the game session's own sector, or clear it while no sector is known.
sub rpc_update ($self, $client, $message) {
    my $action = 'presence.update';
    return unless $self->_require_game($client, $action);
    my $sector = $message->{sector};
    return $self->_reply($client, $action, ok => 0, error => 'Use a numeric sector ID or null')
        unless exists($message->{sector}) && (!defined($sector)
            || (!ref($sector) && $sector =~ /\A[1-9][0-9]{0,9}\z/ && $sector <= 2147483647));
    $sector = 0 + $sector if defined $sector;
    my $faction = $message->{sector_faction_id};
    # Optional display metadata; never use it to grant access or infer identity.
    return $self->_reply($client, $action, ok => 0, error => 'Invalid sector faction ID')
        if defined($faction) && (!defined($sector) || ref($faction)
            || $faction !~ /\A[1-9][0-9]{0,9}\z/ || $faction > 2147483647);
    $faction = 0 + $faction if defined $faction;
    $self->{server}->record_location($client, $sector, $faction);
    return if $client->is_closed;
    $self->_reply($client, $action, ok => 1, sector => $sector);
}

# List only online game characters in the requesting character's own alliance.
sub rpc_list ($self, $client, $message) {
    my $action = 'presence.list';
    return $self->_reply($client, $action, ok => 0, error => 'Presence access change pending')
        if $self->{server}->presence->access_pending($client);
    $self->_alliance_request($client, $action, 'presence_read', undef, sub ($target, $authorized) {
        return { ok => 0, error => 'Presence access change pending' }
            if $self->{server}->presence->access_pending($target);
        my $alliance = $authorized->{alliance_id};
        my $result = { ok => 1, alliance_id => $alliance,
            characters => $self->{server}->alliance_presence($alliance) };
        return { ok => 0, error => 'Presence result too large' }
            if length(Skynet::Protocol::encode({ action => $action . '_result', %$result })) > Skynet::Protocol::MAX_FRAME;
        return $result;
    });
}

# Start a game client's live roster with a permission-checked snapshot.
sub rpc_subscribe ($self, $client, $message) {
    my $action = 'presence.subscribe';
    return unless $self->_require_game($client, $action);
    my $presence = $self->{server}->presence;
    my $watch = $presence->watch($client);
    $presence->refresh;
    return $self->_reply($client, $action, ok => 0, error => 'Presence access change pending')
        if $presence->access_pending($client);
    $self->_alliance_request($client, $action, 'presence_read', undef, sub ($target, $authorized) {
        return $self->{server}->presence->subscribe($target, $watch, $authorized->{alliance_id});
    });
}

1;
