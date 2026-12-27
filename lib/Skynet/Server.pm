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
use Skynet::Database;
use Skynet::RPC;
use Skynet::RPC::System;
use Skynet::RPC::Account;
use Skynet::RPC::Alliance;
use Skynet::RPC::Chat;
use Skynet::RPC::Asteroid;

# Create a server with its own loop, connection registry, and RPC router.
sub new ($class, %option) {
    my $host = delete($option{host}) // '127.0.0.1';
    my $port = delete($option{port}) // 6736;
    my $worker = delete($option{worker}) // "bin/skynet-db-worker";
    my $database_path = delete($option{database_path}) // 'skynet.sqlite3';
    croak 'database_path must be a nonempty string'
        if ref($database_path) || !length($database_path);
    croak 'host must be a nonempty string'
        if ref($host) || !length($host);
    croak 'port must be an integer from 0 to 65535'
        if ref($port) || $port !~ /\A[0-9]{1,5}\z/ || $port > 65535;
    croak 'Unknown options: ' . join(', ', sort keys %option) if %option;

    my $self = bless {
        host        => $host,
        port        => $port,
        loop        => Linux::Event::Loop->new,
        listener    => undef,
        connections => {},
        membership_pending => {},
        next_id     => 0,
        worker       => $worker,
        database_path => $database_path,
        database     => undef,
    }, $class;
    $self->{rpc} = Skynet::RPC->new(
        system => Skynet::RPC::System->new(server => $self),
        account => Skynet::RPC::Account->new(server => $self),
        alliance => Skynet::RPC::Alliance->new(server => $self),
        chat => Skynet::RPC::Chat->new(server => $self),
        asteroid => Skynet::RPC::Asteroid->new(server => $self),
    );
    return $self;
}

# Return the event loop.
sub loop ($self) { $self->{loop} }

# Return the asynchronous database interface while the server is running.
sub database ($self) { $self->{database} }

# Permit development account RPCs only on an explicitly loopback listener.
sub development_accounts ($self) {
    return $self->{host} eq '127.0.0.1' || $self->{host} eq '::1';
}

# Return the actual listening port, if the listener is active.
sub port ($self) {
    return $self->{listener} ? $self->{listener}->port : undef;
}

# Find an active connection by its assigned ID.
sub connection ($self, $id) {
    return $self->{connections}{$id};
}

# Count the connections currently registered.
sub connection_count ($self) {
    return scalar keys %{ $self->{connections} };
}

# Find a live character by ID when checking an affected membership.
sub active_character ($self, $id) {
    for my $client (values %{ $self->{connections} }) {
        my $character = $client->character or next;
        return $character if $character->id == $id;
    }
    return;
}

# Return a confirmed alliance ID only when no membership change is in flight.
sub alliance_id ($self, $client) {
    my $character = $client->character or return;
    return if $self->{membership_pending}{ $character->id };
    return $character->alliance_id;
}

# Pause alliance delivery to a character while the worker changes membership.
# Only one membership mutation for the same character may be in flight.
sub begin_membership_change ($self, $id) {
    return 0 if $self->{membership_pending}{$id};
    $self->{membership_pending}{$id} = 1;
    return 1;
}

# Apply a membership result to every connection selecting the affected character.
# An uncertain write invalidates membership instead of retaining stale authority.
sub finish_membership_change ($self, $id, $reply, $confirmed, $alliance = undef) {
    if (!$confirmed || $reply->{ok}) {
        for my $client (values %{ $self->{connections} }) {
            my $character = $client->character or next;
            next unless $character->id == $id;
            $character->set_membership($alliance, $confirmed);
        }
    }
    delete $self->{membership_pending}{$id};
}

# Send one message to authenticated connections matching every supplied filter.
# Only confirmed membership may satisfy an alliance filter.
sub broadcast ($self, $message, %filter) {
    for my $name (qw(player_id character_id alliance)) {
        next unless exists $filter{$name};
        my $id = $filter{$name};
        croak "Broadcast filter $name requires an ID"
            unless defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]*\z/;
    }
    my $require_character = delete $filter{require_character};
    my $player_id = delete $filter{player_id};
    my $character_id = delete $filter{character_id};
    my $alliance_filter = exists $filter{alliance};
    my $alliance_id = delete $filter{alliance};
    croak 'Unknown broadcast filters: ' . join(', ', sort keys %filter) if %filter;

    my $delivered = 0;
    for my $client (values %{ $self->{connections} }) {
        next if $client->is_closed || !$client->authenticated;
        next if defined($player_id) && $client->player->id != $player_id;
        my $character = $client->character;
        next if ($require_character || defined($character_id) || $alliance_filter) && !$character;
        next if defined($character_id) && $character->id != $character_id;
        if ($alliance_filter) {
            my $current = $self->alliance_id($client);
            next unless defined($current) && $current == $alliance_id;
        }
        # A failed recipient must not close the sending connection.
        my $sent = eval { $client->send_message($message); 1 };
        if ($sent) { ++$delivered }
        else { $client->close }
    }
    return $delivered;
}

# Start the database worker, verify readiness, and then start listening.
sub start ($self) {
    return $self->port if $self->{listener};

    # The listener and each Stream may outlive their callbacks' caller.
    # Do not let these callbacks keep the owning server alive.
    my $server = $self;
    weaken($server);

    my $started = eval {
        $self->{database} = Skynet::Database->new(
            loop => $self->loop,
            command => [$^X, $self->{worker}, '--database', $self->{database_path}],
        );

        # Wait for SQLite initialization before accepting network clients.
        # This is startup only; RPC requests never wait on the event loop.
        my $ready;
        $self->database->request('system.ping', {}, sub ($reply) { $ready = $reply });
        $self->loop->run_once(50) until $ready;
        die "Database startup failed: $ready->{error}\n" unless $ready->{ok};

        $self->{listener} = Linux::Event::IO::Sock::Listener->new(
            loop => $self->loop,
            host => $self->{host},
            port => $self->{port},
            stream => {
                class => 'Skynet::Connection',
                on_close => sub ($client) {
                    # Remove the Stream from the active registry.
                    $server->_disconnected($client) if $server;
                },
            },
            on_accept => sub ($listener, $client) {
                # Register a new Stream, or close it if the server is gone.
                if ($server) {
                    $server->_connected($client);
                }
                else {
                    $client->close;
                }
            },
            on_error => sub ($listener, $error) {
                # Report listener failures without printing message payloads.
                warn "Listener error: $error\n";
            },
        );
        1;
    };
    unless ($started) {
        my $error = $@;
        $self->stop;
        die $error;
    }

    say "Database worker started (PID " . $self->database->pid . ")";
    say "Listening on $self->{host} port " . $self->port;
    return $self->port;
}

# Assign a new ID and fresh application state to an accepted connection.
sub _connected ($self, $client) {
    my $id = ++$self->{next_id};

    $client->data({
        id     => $id,
        player => undef,
        character => undef,
        identity_sequence => 0,
        rpc    => $self->{rpc},
    });

    $self->{connections}{$id} = $client;
    say "Connection $id opened";
}

# Remove a closed connection and release its RPC reference.
sub _disconnected ($self, $client) {
    my $id = $client->id;
    return unless defined($id);
    return unless delete $self->{connections}{$id};
    delete $client->data->{rpc};
    delete $client->data->{identity_pending};
    delete $client->data->{game_session};
    $client->data->{player} = undef;
    $client->data->{character} = undef;
    say "Connection $id closed";
}

# Close the listener and all active connections, then stop the event loop.
sub stop ($self) {
    my $listener = delete $self->{listener};
    $listener->close if $listener;

    # Take a list first: closing a Stream removes it from the registry.
    for my $client (values %{ $self->{connections} }) {
        $client->close;
    }

    if (my $database = delete $self->{database}) {
        $database->shutdown;
    }
    $self->{membership_pending} = {};
    $self->loop->stop;
    return;
}

# Run in the foreground and handle SIGINT and SIGTERM cleanly.
sub run ($self) {
    my $server = $self;
    weaken($server);

    my $stopping = 0;
    my $signal = Linux::Event::Kernel::Signal->new(
        loop    => $self->loop,
        signals => [SIGINT, SIGTERM],
        on_signal => sub ($signal, $number, $count) {
            # Leave socket cleanup to run() after the event loop stops.
            $stopping = 1;
            $server->loop->stop if $server;
        },
    );

    my $ok = eval {
        $self->start;
        $self->loop->run unless $stopping;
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

The server owns the event loop, listener, active connections, and database worker. It runs in
the foreground. Incoming JSON messages are dispatched to RPC handlers.

=head1 METHODS

=head2 new

Creates a server. The default address is C<127.0.0.1> and the default port is
C<6736>. Pass C<port =E<gt> 0> to let the kernel choose a free port.
The default SQLite file is C<skynet.sqlite3>; set C<database_path> to change it.

=head2 start

Starts the database worker and waits for it to be ready. Then starts
listening and returns the bound port.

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
the listener, every accepted connection, and the database worker.

=head2 stop

Closes the listener and all active connections, then stops the loop. It is
safe to call more than once.

=cut
