package Skynet::Connection;

use v5.36;
use parent 'Linux::Event::IO::Sock::Stream';
use Skynet::Protocol;
use Linux::Event::Framer 'U32BE',
    max_frame => Skynet::Protocol::MAX_FRAME;

# Cap queued output so a slow client cannot grow the queue without limit.
sub stream_tuning ($class) {
    return { max_pending_bytes => 2_097_152 };
}

# Return the ID assigned when this connection was accepted.
sub id ($self) {
    my $state = $self->data;
    return $state ? $state->{id} : undef;
}

# Return the player associated with this connection, if logged in.
sub player ($self) { $self->data->{player} }

# Return the currently selected character, if any.
sub character ($self) { $self->data->{character} }

# Report whether this connection has an authenticated account.
sub authenticated ($self) { defined $self->player }

# Encode a message and let the native framer prepend its payload byte length.
sub send_message ($self, $message) {
    return $self->send(Skynet::Protocol::encode($message));
}

# Decode a complete frame and pass a valid message to the RPC router.
sub on_message ($self, $bytes) {
    my $message = eval { Skynet::Protocol::decode($bytes) } or return;
    my $rpc = $self->data->{rpc} or return;

    # A handler failure must not bring down other clients.
    my $ok = eval { $rpc->dispatch($self, $message); 1 };
    if (!$ok) {
        warn "RPC handler failed on connection " . $self->id . "\n";
        $self->close;
    }
}

# Close the Stream when the peer has finished sending.
sub on_eof ($self) {
    $self->close;
}

# Report transport and framing errors in the terminal.
sub on_error ($self, $error) {
    warn "Connection error: $error\n";
}

1;

__END__

=head1 NAME

Skynet::Connection - An accepted Skynet network connection

=head1 DESCRIPTION

A subclass of Linux::Event's Stream. The server assigns a unique connection ID
and a separate state hash to each accepted Stream. The native framer splits
incoming UTF-8 JSON using a four-byte big-endian payload length. Invalid JSON and unknown actions
are ignored. Oversized frames close the connection.

=head2 id

Returns the ID assigned by the server, or undef before acceptance.

=head2 send_message($message)

Sends a Perl hash reference as a JSON message with a four-byte big-endian payload length.

=cut
