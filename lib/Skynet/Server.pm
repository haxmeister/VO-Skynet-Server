package Skynet::Server;

use v5.36;

our $VERSION = '0.001';

use Carp qw(croak);
use POSIX qw(SIGINT SIGTERM);
use Scalar::Util qw(weaken);

use Linux::Event 0.122;
use Linux::Event::Loop;
use Linux::Event::IO::Sock::Listener;
use Linux::Event::Kernel::Signal;
use Skynet::Connection;

sub new ($class, %option) {
    my $host = delete($option{host}) // '127.0.0.1';
    my $port = delete($option{port}) // 6736;
    croak 'host must be a nonempty string'
        if ref($host) || !length($host);
    croak 'port must be an integer from 0 to 65535'
        if ref($port) || $port !~ /\A[0-9]{1,5}\z/ || $port > 65535;
    croak 'Unknown options: ' . join(', ', sort keys %option) if %option;

    return bless {
        host        => $host,
        port        => $port,
        loop        => Linux::Event::Loop->new,
        listener    => undef,
        connections => {},
        next_id     => 0,
    }, $class;
}

sub loop ($self) { $self->{loop} }

sub port ($self) {
    return $self->{listener} ? $self->{listener}->port : undef;
}

sub connection ($self, $id) {
    return $self->{connections}{$id};
}

sub connection_count ($self) {
    return scalar keys %{ $self->{connections} };
}

sub start ($self) {
    return $self->port if $self->{listener};

    # The listener and each Stream may outlive their callbacks' caller.
    # Do not let these callbacks keep the owning server alive.
    my $server = $self;
    weaken($server);

    $self->{listener} = Linux::Event::IO::Sock::Listener->new(
        loop => $self->loop,
        host => $self->{host},
        port => $self->{port},
        stream => {
            class => 'Skynet::Connection',
            on_close => sub ($client) {
                $server->_disconnected($client) if $server;
            },
        },
        on_accept => sub ($listener, $client) {
            if ($server) {
                $server->_connected($client);
            }
            else {
                $client->close;
            }
        },
        on_error => sub ($listener, $error) {
            warn "Listener error: $error\n";
        },
    );

    say "Listening on $self->{host} port " . $self->port;
    return $self->port;
}

sub _connected ($self, $client) {
    my $id = ++$self->{next_id};

    $client->data({
        id     => $id,
        player => undef,
    });

    $self->{connections}{$id} = $client;
    say "Connection $id opened";
}

sub _disconnected ($self, $client) {
    my $id = $client->id;
    return unless defined($id);
    return unless delete $self->{connections}{$id};
    say "Connection $id closed";
}

sub stop ($self) {
    my $listener = delete $self->{listener};
    $listener->close if $listener;

    # Take a list first: closing a Stream removes it from the registry.
    for my $client (values %{ $self->{connections} }) {
        $client->close;
    }

    $self->loop->stop;
    return;
}

sub run ($self) {
    my $server = $self;
    weaken($server);

    my $signal = Linux::Event::Kernel::Signal->new(
        loop    => $self->loop,
        signals => [SIGINT, SIGTERM],
        on_signal => sub ($signal, $number, $count) {
            $server->loop->stop if $server;
        },
    );

    my $ok = eval {
        $self->start;
        $self->loop->run;
        1;
    };
    my $error = $@;

    $self->stop;
    $signal->cancel;
    die $error unless $ok;

    say "Server stopped";
    return;
}

1;

__END__

=head1 NAME

Skynet::Server - The Skynet TCP server

=head1 SYNOPSIS

  use Skynet::Server;

  my $server = Skynet::Server->new(
      host => '127.0.0.1',
      port => 6736,
  );

  $server->run;

=head1 DESCRIPTION

The server owns the event loop, listener, and active connections. It runs in
the foreground. This first milestone accepts connections but does not process
application messages.

=head1 METHODS

=head2 new

Creates a server. The default address is C<127.0.0.1> and the default port is
C<6736>. Pass C<port =E<gt> 0> to let the kernel choose a free port.

=head2 start

Starts listening and returns the bound port. Does not run the event loop.

=head2 loop

Returns the Linux::Event loop.

=head2 port

Returns the bound port while listening, or undef otherwise.

=head2 connection($id)

Returns the active connection with this ID, or undef if it is not present.

=head2 connection_count

Returns the number of active connections.

=head2 run

Runs the server in the foreground. SIGINT or SIGTERM stops the loop and closes
the listener and every accepted connection.

=head2 stop

Closes the listener and all active connections, then stops the loop. It is
safe to call more than once.

=cut
