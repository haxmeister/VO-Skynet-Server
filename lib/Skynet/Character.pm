package Skynet::Character;

use v5.36;
use Skynet::Appearance;

# Represent a selected character owned by a Skynet player.
sub new ($class, %data) {
    return bless {
        id => $data{id}, player_id => $data{player_id}, name => $data{name},
        vo_character_id => $data{vo_character_id},
        Skynet::Appearance::fields(\%data),
        alliance_id => $data{alliance_id}, admin_character_id => $data{admin_character_id},
        membership_known => exists $data{alliance_id},
    }, $class;
}

# Return the persistent Skynet character ID.
sub id ($self) { $self->{id} }

# Return the ID of the owning Skynet account.
sub player_id ($self) { $self->{player_id} }

# Return the character's name.
sub name ($self) { $self->{name} }

# Return the permanent VO ID supplied during login, when linked.
sub vo_character_id ($self) { $self->{vo_character_id} }

# Return the last confirmed alliance ID, or undef for no known membership.
sub alliance_id ($self) { $self->{membership_known} ? $self->{alliance_id} : undef }

# Tell whether the current membership is confirmed, including no alliance.
sub membership_known ($self) { $self->{membership_known} }

# Report whether the character is the administrator of its confirmed alliance.
sub alliance_admin ($self) {
    return defined($self->alliance_id) && defined($self->{admin_character_id})
        && $self->{admin_character_id} == $self->id;
}

# Update the live membership after a database result; unknown outcomes fail closed.
sub set_membership ($self, $alliance, $known = 1) {
    $self->{membership_known} = $known;
    $self->{alliance_id} = $alliance ? $alliance->{id} : undef;
    $self->{admin_character_id} = $alliance ? $alliance->{admin_character_id} : undef;
}

# Display information for chat, presence and sightings. No account or VO ID.
sub display_identity ($self) {
    return { id => $self->id, name => $self->name, Skynet::Appearance::fields($self) };
}

# Return the public character identity, not a verified VO identity.
sub as_hash ($self) {
    my $identity = $self->display_identity;
    $identity->{player_id} = $self->player_id;
    $identity->{vo_character_id} = 0 + $self->vo_character_id if defined $self->vo_character_id;
    return $identity;
}

1;
