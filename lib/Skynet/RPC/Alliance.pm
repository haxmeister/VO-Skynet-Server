package Skynet::RPC::Alliance;

use v5.36;
use parent 'Skynet::RPC::Handler';

# Run an alliance operation using only the identity selected on this connection.
sub _perform ($self, $client, $action, $message, @fields) {
    return unless $self->_enabled($client, $action) && $self->_require_player($client, $action);
    my $character = $client->character;
    return $self->_reply($client, $action, ok => 0, error => 'Select a character first')
        unless $character;
    my %params = (player_id => $client->player->id, character_id => $character->id);

    for my $field (@fields) {
        my $value = $message->{$field};
        if ($field eq 'name') {
            return $self->_reply($client, $action, ok => 0, error => 'Name required')
                unless defined($value) && !ref($value) && length($value);
            if ($action eq 'alliance.create' && ($value !~ /\S/ || length($value) > 64)) {
                return $self->_reply($client, $action, ok => 0,
                    error => 'Alliance name must be nonblank and at most 64 characters');
            }
        }
        elsif ($field eq 'permission') {
            return $self->_reply($client, $action, ok => 0, error => 'Invalid permission')
                unless defined($value) && !ref($value) && $value =~ /\A[a-z][a-z0-9_]{0,31}\z/;
        }
        else {
            return $self->_reply($client, $action, ok => 0, error => 'Invalid ' . $field)
                unless defined($value) && !ref($value) && $value =~ /\A[1-9][0-9]{0,14}\z/;
            $value = 0 + $value;
        }
        $params{$field} = $value;
    }

    $self->_request($client, $action, \%params, sub ($target, $result) { return $result });
}

# Get the current alliance and member list.
sub rpc_status ($self, $client, $message) {
    $self->_perform($client, 'alliance.status', $message);
}

# Create an alliance under the selected character.
sub rpc_create ($self, $client, $message) {
    $self->_perform($client, 'alliance.create', $message, 'name');
}

# Look up character IDs by their exact name for invitations.
sub rpc_find_character ($self, $client, $message) {
    $self->_perform($client, 'alliance.find_character', $message, 'name');
}

# Invite another character to the selected character's alliance if permitted.
sub rpc_invite ($self, $client, $message) {
    $self->_perform($client, 'alliance.invite', $message, 'target_character_id');
}

# List invitations for the selected character.
sub rpc_invitations ($self, $client, $message) {
    $self->_perform($client, 'alliance.invitations', $message);
}

# Accept an invitation addressed to the selected character.
sub rpc_accept ($self, $client, $message) {
    $self->_perform($client, 'alliance.accept', $message, 'invitation_id');
}

# Decline an invitation addressed to the selected character.
sub rpc_decline ($self, $client, $message) {
    $self->_perform($client, 'alliance.decline', $message, 'invitation_id');
}

# Leave the selected character's alliance.
sub rpc_leave ($self, $client, $message) {
    $self->_perform($client, 'alliance.leave', $message);
}

# Remove another member of the administrator's own alliance.
sub rpc_remove ($self, $client, $message) {
    $self->_perform($client, 'alliance.remove', $message, 'target_character_id');
}


# Grant a supported named permission to a member of this alliance.
sub rpc_permission_grant ($self, $client, $message) {
    $self->_perform($client, 'alliance.permission_grant', $message, 'target_character_id', 'permission');
}

# Revoke a supported named permission from a member of this alliance.
sub rpc_permission_revoke ($self, $client, $message) {
    $self->_perform($client, 'alliance.permission_revoke', $message, 'target_character_id', 'permission');
}

1;
