package Skynet::RPC::Alliance;

use v5.36;
use parent 'Skynet::RPC::Handler';
use Scalar::Util qw(weaken);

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

    # Membership changes affect all sessions, even if this caller logs out.
    my $settled;
    if ($action =~ /\Aalliance\.(?:create|accept|leave|remove)\z/) {
        return $self->_reply($client, $action, ok => 0, error => 'Identity request pending')
            if $client->data->{identity_pending};
        my $server = $self->{server};
        my $id = $character->id;
        if ($action eq 'alliance.remove') {
            my $alliance_id = $server->alliance_id($client);
            return $self->_reply($client, $action, ok => 0, error => 'Alliance administrator required')
                unless defined($alliance_id) && $character->alliance_admin;
            $id = $params{target_character_id};
            return $self->_reply($client, $action, ok => 0, error => 'Cannot remove the administrator')
                if $id == $character->id;
            # Do not let a foreign administrator pause an unrelated live character.
            my $other = $server->active_character($id);
            return $self->_reply($client, $action, ok => 0, error => 'Target is not a member of this alliance')
                if $other && (!defined($other->alliance_id) || $other->alliance_id != $alliance_id);
        }
        return $self->_reply($client, $action, ok => 0, error => 'Membership change pending')
            unless $server->begin_membership_change($id);
        weaken($server);
        $settled = sub ($reply, $confirmed) {
            return unless $server;
            my $alliance = $reply->{ok} && $action ne 'alliance.remove'
                ? $reply->{result}{alliance} : undef;
            $server->finish_membership_change($id, $reply, $confirmed, $alliance);
        };
    }
    if ($action =~ /\Aalliance\.permission_(?:grant|revoke)\z/
        && $params{permission} =~ /\A(?:standing_(?:read|write)|warranty_write)\z/) {
        my $server = $self->{server};
        weaken($server);
        my $id = $params{target_character_id};
        $settled = sub ($reply, $confirmed) {
            $server->invalidate_standing_access($id) if $server && ($reply->{ok} || !$confirmed);
        };
    }
    if ($action =~ /\Aalliance\.permission_(?:grant|revoke)\z/ && $params{permission} =~ /\A(?:presence_read|sighting_report|sighting_receive)\z/) {
        return $self->_reply($client, $action, ok => 0, error => 'Identity request pending')
            if $client->data->{identity_pending};
        my $server = $self->{server};
        my $alliance = $server->alliance_id($client);
        my $id = $params{target_character_id};
        return $self->_reply($client, $action, ok => 0, error => 'Alliance administrator required')
            unless defined($alliance) && $character->alliance_admin;
        return $self->_reply($client, $action, ok => 0, error => 'Administrator permissions are implicit')
            if $id == $character->id;
        my $other = $server->active_character($id);
        return $self->_reply($client, $action, ok => 0, error => 'Target is not a member of this alliance')
            if $other && (!defined($other->alliance_id) || $other->alliance_id != $alliance);
        my $presence = $params{permission} eq 'presence_read';
        return $self->_reply($client, $action, ok => 0, error => $presence ? 'Presence access change pending' : 'Sighting access change pending')
            unless $presence ? $server->presence->begin_access_change($id, $alliance)
                : $server->begin_sighting_access_change($id, $alliance);
        weaken($server);
        $settled = sub ($reply, $confirmed) {
            return unless $server;
            $presence ? $server->presence->finish_access_change($id)
                : $server->finish_sighting_access_change($id);
        };
    }
    $self->_request($client, $action, \%params, sub ($target, $result) { return $result }, $settled);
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
