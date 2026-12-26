package Skynet::Connection;

use v5.36;
use parent 'Linux::Event::IO::Sock::Stream';

sub id ($self) {
    my $state = $self->data;
    return $state ? $state->{id} : undef;
}

# Transport only for now. The next milestone will add message framing.
sub on_data ($self, $bytes) {
    return;
}

sub on_eof ($self) {
    $self->close;
}

sub on_error ($self, $error) {
    warn "Connection error: $error\n";
}

1;

__END__

=head1 NAME

Skynet::Connection - An accepted Skynet network connection

=head1 DESCRIPTION

A subclass of Linux::Event's Stream. The server assigns a unique connection ID
and its own state hash to each accepted Stream. Incoming bytes are discarded
until the message protocol is added.

=head2 id

Returns the ID assigned by the server, or undef before acceptance.

=cut
