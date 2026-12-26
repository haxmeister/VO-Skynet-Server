package Skynet::Player;

use v5.36;

# Represent the authenticated Skynet account, independently of its connections.
sub new ($class, %data) {
    return bless { id => $data{id}, username => $data{username} }, $class;
}

# Return the persistent account ID.
sub id ($self) { $self->{id} }

# Return the account's username.
sub username ($self) { $self->{username} }

# Return only the identity fields that may be sent to a client.
sub as_hash ($self) {
    return { id => $self->id, username => $self->username };
}

1;
