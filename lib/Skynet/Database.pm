package Skynet::Database;

use v5.36;
use Carp qw(croak);
use POSIX qw(SIGINT SIGTERM SIGKILL);
use Scalar::Util qw(weaken);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);

use Linux::Event::Kernel::Process;
use Linux::Event::Kernel::Timer;
use Skynet::Protocol;

use constant MAX_FRAME => 1_048_576;
use constant MAX_PENDING => 128;

# Spawn the standalone worker and attach its pipes to the main event loop.
sub new ($class, %option) {
    my $loop = delete $option{loop} or croak 'loop is required';
    my $path = delete($option{database_path}) // 'skynet.sqlite3';
    my $command = delete $option{command}
        // [$^X, 'bin/skynet-db-worker', '--database', $path];
    my $timeout = delete $option{timeout} // 5;
    croak 'Unknown database options' if %option;
    croak 'timeout must be positive' unless $timeout > 0;

    my $self = bless {
        loop => $loop, timeout => $timeout, next_id => 0,
        pending => {}, input => '', available => 1,
    }, $class;
    my $db = $self;
    weaken($db);

    $self->{process} = Linux::Event::Kernel::Process->spawn(
        loop              => $loop,
        command           => $command,
        stdin             => 'pipe',
        stdout            => 'pipe',
        stderr            => 'inherit',
        unblock_signals   => [SIGINT, SIGTERM],
        max_pending_stdin => 2_097_152,
        on_stdout => sub ($process, $bytes) {
            # Process complete response lines without blocking.
            $db->_receive($bytes) if $db;
        },
        on_error => sub ($process, $error) {
            # A broken pipe or process error makes the worker unavailable.
            warn "Database IPC error: $error\n";
            $db->_failed('Database IPC failed') if $db;
        },
        on_exit => sub ($process) {
            # Complete requests that did not receive a response.
            warn "Database worker exited unexpectedly\n"
                if $db && $db->{available};
            $db->_failed('Database worker exited') if $db;
        },
    );
    return $self;
}

# Return whether the worker can accept new requests.
sub available ($self) {
    return $self->{available} && $self->{process}->is_running;
}

# Return the child PID for diagnostics and tests.
sub pid ($self) { $self->{process}->pid }

# Return the number of requests awaiting callbacks.
sub pending_count ($self) { scalar keys %{ $self->{pending} } }

# Submit an operation and retain its callback until a response or timeout.
# An optional settlement callback observes the actual outcome even after a timeout.
sub request ($self, $operation, $params, $callback, $settled = undef) {
    croak 'callback must be a code reference' unless ref($callback) eq 'CODE';
    croak 'settlement callback must be a code reference' if defined($settled) && ref($settled) ne 'CODE';
    croak 'operation must be a string' unless defined($operation) && !ref($operation);
    croak 'params must be a hash reference' unless ref($params) eq 'HASH';

    unless ($self->available && $self->pending_count < MAX_PENDING) {
        my $reply = { ok => 0, error => 'Database unavailable or busy' };
        $self->_settle($settled, $reply, 1) if $settled; # Not sent; no change.
        $self->_invoke($callback, $reply);
        return;
    }
    my $id = ++$self->{next_id};
    my $bytes = Skynet::Protocol::encode({
        id => $id, operation => $operation, params => $params,
    });
    if (length($bytes) > MAX_FRAME) {
        my $reply = { ok => 0, error => 'Database request too large' };
        $self->_settle($settled, $reply, 1) if $settled;
        $self->_invoke($callback, $reply);
        return;
    }

    my $db = $self;
    weaken($db);
    my $timer = Linux::Event::Kernel::Timer->new(
        loop => $self->{loop}, after => $self->{timeout},
        on_timer => sub ($timer) {
            # Expire the caller, but retain a required settlement until the worker answers.
            $db->_timeout($id) if $db;
        },
    );
    $self->{pending}{$id} = { callback => $callback, timer => $timer, settled => $settled };

    my $written = eval { $self->{process}->write_stdin($bytes . "\n") };
    # Zero means queued with backpressure, not failure.
    $self->_failed('Database request could not be sent') unless defined $written;
    return $id;
}

# Split incoming pipe chunks into full JSON responses and match request IDs.
sub _receive ($self, $bytes) {
    return unless $self->{available};
    $self->{input} .= $bytes;
    while ($self->{input} =~ s/\A([^\n]*)\n//) {
        my $line = $1;
        my $reply = length($line) <= MAX_FRAME
            ? eval { Skynet::Protocol::decode($line) } : undef;
        if (!$reply || !defined($reply->{id}) || ref($reply->{id})
            || $reply->{id} !~ /\A[1-9][0-9]{0,15}\z/
            || !defined($reply->{ok}) || ref($reply->{ok})
            || $reply->{ok} !~ /\A[01]\z/) {
            $self->_failed('Invalid database response');
            return;
        }
        my $id = delete $reply->{id};
        $self->_complete($id, $reply, 1);
        return unless $self->{available};
    }
    $self->_failed('Database response too large')
        if length($self->{input}) > MAX_FRAME;
}

# Expire the caller without forgetting a write whose actual outcome matters.
sub _timeout ($self, $id) {
    my $entry = $self->{pending}{$id} or return;
    my $reply = { ok => 0, error => 'Database request timed out' };
    unless ($entry->{settled}) {
        $self->_complete($id, $reply);
        return;
    }
    my $timer = delete $entry->{timer};
    $timer->cancel if $timer;
    my $callback = delete $entry->{callback};
    $self->_invoke($callback, $reply) if $callback;
}

# Release a pending request, settling shared state before replying to its caller.
# A confirmed outcome is a worker response or a request that was never sent.
sub _complete ($self, $id, $reply, $confirmed = 0) {
    my $entry = delete $self->{pending}{$id} or return;
    $entry->{timer}->cancel if $entry->{timer};
    $self->_settle($entry->{settled}, $reply, $confirmed) if $entry->{settled};
    $self->_invoke($entry->{callback}, $reply) if $entry->{callback};
}

# Run a settlement callback even if the original caller timed out or disconnected.
sub _settle ($self, $callback, $reply, $confirmed) {
    eval { $callback->($reply, $confirmed); 1 } or warn "Database settlement callback failed\n";
}

# Isolate callback exceptions so one application error does not stop the loop.
sub _invoke ($self, $callback, $reply) {
    eval { $callback->($reply); 1 } or warn "Database callback failed\n";
}

# Fail every remaining callback and reject further work after an IPC failure.
sub _failed ($self, $error) {
    $self->{available} = 0;
    $self->{input} = '';
    $self->_complete($_, { ok => 0, error => $error })
        for keys %{ $self->{pending} };
}

# Pump the loop until the child exits, up to the given shutdown deadline.
sub _wait_for_exit ($self, $seconds) {
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + $seconds;
    while (!$self->{process}->is_terminal) {
        return 0 if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $self->{loop}->run_once(50);
    }
    return 1;
}

# Close stdin, reap the child, and escalate only if EOF does not finish it.
# Call this outside event dispatch, after closing the network clients.
sub shutdown ($self) {
    $self->_failed('Database shutting down');
    my $process = $self->{process};
    return if $process->is_terminal;
    eval { $process->close_stdin };
    return if $self->_wait_for_exit(2);
    eval { $process->signal(SIGTERM) };
    return if $self->_wait_for_exit(1);
    eval { $process->signal(SIGKILL) };
    die "Database worker did not exit\n" unless $self->_wait_for_exit(2);
}

1;

__END__

=head1 NAME

Skynet::Database - Asynchronous requests to the database worker

=head1 SYNOPSIS

  my $db = Skynet::Database->new(loop => $loop);
  $db->request('system.ping', {}, sub ($reply) {
      say $reply->{ok} ? 'Success' : $reply->{error};
  });

=head1 DESCRIPTION

The worker runs in a separate program. Requests and replies are newline-delimited
JSON over private pipes. Callbacks remain in the main process. They receive a
hash containing C<ok> and either C<result> or C<error>. Rejected requests
can complete immediately. A timeout releases the caller callback but does not
cancel work already sent to the worker. An optional fourth argument is a settlement callback that
receives the reply and a confirmation flag when the write actually settles;
this is retained within the pending-request limit until the reply arrives or
the worker fails. A false confirmation means the outcome is unknown.

Call C<shutdown> outside event dispatch to close and reap the worker. No SQLite
connection is opened by this module.

=cut
