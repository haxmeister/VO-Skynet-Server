package Skynet::Mail;

use v5.36;
use Carp qw(croak);
use POSIX qw(SIGINT SIGTERM SIGKILL isfinite);
use Scalar::Util qw(weaken looks_like_number);

use Linux::Event::Kernel::Process;
use Linux::Event::Kernel::Timer;
use Skynet::Mail::Template;

use constant MAX_PENDING => 4;
use constant MAX_MESSAGE => 16_384;

sub new ($class, %option) {
    my $loop = delete $option{loop} or croak 'loop is required';
    my $from = delete($option{from}) // Skynet::Mail::Template::FROM;
    my $website = delete($option{website}) // Skynet::Mail::Template::WEBSITE;
    my $command = delete($option{command}) // ['/usr/bin/msmtp', '-t'];
    my $timeout = delete($option{timeout}) // 30;
    croak 'Unknown mail options' if %option;
    croak 'Invalid website URL' unless Skynet::Mail::Template::valid_website($website);
    croak 'Invalid sender address' unless Skynet::Mail::Template::valid_address($from);
    croak 'Mail command must be a nonempty array of arguments'
        unless ref($command) eq 'ARRAY' && @$command
            && !grep { !defined($_) || ref($_) || /\0/ } @$command;
    croak 'Mail timeout must be positive'
        unless looks_like_number($timeout) && isfinite($timeout) && $timeout > 0;

    return bless {
        loop => $loop, from => $from, website => $website, command => [@$command],
        timeout => $timeout, pending => {}, next_id => 0,
    }, $class;
}

sub pending_count ($self) { scalar keys %{ $self->{pending} } }

# Submit a mail job. Normal delivery never waits for SMTP in the main loop.
# Keep the mail object alive until its pending jobs have finished.
sub send ($self, $params, $callback) {
    croak 'Mail parameters must be a hash reference' unless ref($params) eq 'HASH';
    croak 'Mail callback must be a code reference' unless ref($callback) eq 'CODE';
    my $message = Skynet::Mail::Template::message(%$params, from => $self->{from}, website => $self->{website});
    croak 'Mail message too large' if length($message) > MAX_MESSAGE;
    if ($self->pending_count >= MAX_PENDING) {
        _invoke($callback, { ok => 0, error => 'Mail service busy' });
        return;
    }
    my $id = ++$self->{next_id};
    my $mail = $self;
    weaken($mail);
    my $job = $self->{pending}{$id} = { callback => $callback };

    my $started = eval {
        $job->{timer} = Linux::Event::Kernel::Timer->new(
            loop => $self->{loop}, after => $self->{timeout},
            on_timer => sub ($timer) {
                $mail->_abort($id, 'Mail delivery timed out') if $mail;
            },
        );
        $job->{process} = Linux::Event::Kernel::Process->spawn(
            loop => $self->{loop},
            command => $self->{command},
            stdin => 'pipe',
            stdout => 'null',
            stderr => 'null',
            unblock_signals => [SIGINT, SIGTERM],
            max_pending_stdin => MAX_MESSAGE,
            on_error => sub ($process, $error) {
                $mail->_abort($id, 'Mail delivery failed') if $mail;
            },
            on_exit => sub ($process) {
                $mail->_exited($id, $process) if $mail;
            },
        );
        1;
    };
    unless ($started) {
        $self->_complete($id, { ok => 0, error => 'Mail sender could not start' });
        return;
    }

    # A return of zero means queued, not failed. close_stdin drains the queue.
    my $written = eval { $job->{process}->write_stdin($message) };
    if (defined $written) {
        my $closed = eval { $job->{process}->close_stdin; 1 };
        $self->_abort($id, 'Mail delivery failed') unless $closed;
    } else {
        $self->_abort($id, 'Mail delivery failed');
    }
    return $id;
}

# Wait for the child exit event even after failure or timeout so it is reaped.
sub _abort ($self, $id, $error) {
    my $job = $self->{pending}{$id} or return;
    $job->{error} //= $error;
    my $process = $job->{process};
    if ($process && $process->is_running) {
        eval { $process->signal(SIGKILL) };
    } else {
        $self->_complete($id, { ok => 0, error => $job->{error} });
    }
}

sub _exited ($self, $id, $process) {
    my $job = $self->{pending}{$id} or return;
    if ($job->{error} || !defined($process->exit_code) || $process->exit_code != 0) {
        $self->_complete($id, { ok => 0, error => $job->{error} // 'Mail delivery failed' });
    } else {
        $self->_complete($id, { ok => 1 });
    }
}

sub _complete ($self, $id, $reply) {
    my $job = delete $self->{pending}{$id} or return;
    $job->{timer}->cancel if $job->{timer};
    _invoke($job->{callback}, $reply);
}

# Called outside event dispatch when stopping the server. Reap active senders.
sub cancel_pending ($self) {
    $self->_abort($_, 'Mail delivery cancelled') for keys %{ $self->{pending} };
    $self->{loop}->run_once(20) while $self->pending_count;
}

# Do not put SMTP output, addresses or password-reset links into logs.
sub _invoke ($callback, $reply) {
    eval { $callback->($reply); 1 } or warn "Mail callback failed\n";
}

1;
