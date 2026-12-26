package Skynet::Desktop::Connection;

use v5.36;
use parent 'Linux::Event::IO::Sock::Stream';
use Skynet::Protocol;
use Linux::Event::Framer 'Delimiter', "\n",
    max_frame => Skynet::Protocol::MAX_FRAME;

# Send a message using the same encoding and framing as the server.
sub send_message ($self, $message) {
    return $self->send(Skynet::Protocol::encode($message));
}

# Deliver a decoded server message and its original bytes to the client UI.
sub on_message ($self, $bytes) {
    my $message = eval { Skynet::Protocol::decode($bytes) };
    unless ($message) {
        warn "Invalid JSON from server\n";
        $self->close;
        return;
    }
    $self->data->{receive}->($message, $bytes);
}

# End the connection when the server closes its sending side.
sub on_eof ($self) {
    $self->close;
}

1;
