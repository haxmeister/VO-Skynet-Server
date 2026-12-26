package Skynet::Character;

use v5.36;

# Represent a selected character owned by a Skynet player.
sub new ($class, %data) {
    return bless {
        id => $data{id}, player_id => $data{player_id}, name => $data{name},
    }, $class;
}

# Return the persistent Skynet character ID.
sub id ($self) { $self->{id} }

# Return the ID of the owning Skynet account.
sub player_id ($self) { $self->{player_id} }

# Return the character's name.
sub name ($self) { $self->{name} }

# Return the public character identity, not a verified VO identity.
sub as_hash ($self) {
    return { id => $self->id, player_id => $self->player_id, name => $self->name };
}

1;
