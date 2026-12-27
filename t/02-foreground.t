use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3;
use IO::Socket::INET;
use IO::Select;
use POSIX qw(WNOHANG);
use Symbol qw(gensym);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC sleep);

# Bounded reads keep a failed startup or signal test from hanging prove.
sub wait_for_output ($select, $output, $pattern) {
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 5;
    while ($$output !~ $pattern) {
        my $left = $deadline - clock_gettime(CLOCK_MONOTONIC);
        return 0 if $left <= 0;
        for my $fh ($select->can_read($left)) {
            my $n = sysread($fh, my $bytes, 4096);
            if (!defined($n) || !$n) {
                $select->remove($fh);
            }
            else {
                $$output .= $bytes;
            }
        }
        return 0 unless $select->count || $$output =~ $pattern;
    }
    return 1;
}

my $child;
END {
    if ($child) {
        kill 'KILL', $child;
        waitpid($child, 0);
    }
}

# Start the foreground executable and verify signal-driven shutdown.
sub check_shutdown ($signal) {
    my $directory = tempdir(CLEANUP => 1);
    my $err = gensym;
    $child = open3(my $in, my $out, $err,
        $^X, "$FindBin::Bin/../bin/skynet-server", '--port', '0',
        '--database', "$directory/test.sqlite3");
    close $in;
    my $select = IO::Select->new($out, $err);
    my $output = '';

    unless (wait_for_output($select, \$output, qr/Listening on 127\.0\.0\.1 port (\d+)/)) {
        diag($output);
        BAIL_OUT('Server did not start');
    }
    my ($port) = $output =~ /Listening on 127\.0\.0\.1 port (\d+)/;
    my ($worker_pid) = $output =~ /Database worker started \(PID (\d+)\)/;
    ok($worker_pid, 'worker PID reported');
    ok($port > 0, 'foreground server reports its bound port');

    my $peer = IO::Socket::INET->new(
        PeerAddr => '127.0.0.1', PeerPort => $port, Proto => 'tcp',
        Timeout => 3,
    ) or BAIL_OUT("Connect failed: $!");

    ok(wait_for_output($select, \$output, qr/Connection 1 opened/),
        'client is registered');

    # The manual ping tool speaks framed TCP to the real foreground server.
    open my $ping, '-|', $^X, "$FindBin::Bin/../tools/skynet-ping", '--port', $port
        or BAIL_OUT("Could not run ping tool: $!");
    my $ping_result = do { local $/; <$ping> };
    ok(close($ping), 'manual ping tool exited successfully');
    like($ping_result, qr/system\.pong received: PASS/, 'manual ping tool received pong');

    is(kill($signal, $child), 1, "sent $signal");
    ok(wait_for_output($select, \$output, qr/Server stopped/),
        'foreground server reports clean shutdown') or diag($output);
    like($output, qr/Connection 1 closed/, 'connected client was closed');
    if (ok(IO::Select->new($peer)->can_read(3), 'client observes closure')) {
        is(sysread($peer, my $bytes, 1), 0, 'client sees EOF');
    }
    close $peer;

    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 3;
    while (1) {
        my $pid = waitpid($child, WNOHANG);
        if ($pid == $child) {
            my $status = $?;
            undef $child;
            is($status, 0, 'server exited normally');
            last;
        }
        BAIL_OUT('Server did not exit') if
            clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        sleep 0.02;
    }
    ok(!kill(0, $worker_pid), 'worker exited and was reaped') if $worker_pid;
    close $out;
    close $err;
}

subtest 'Ctrl+C (SIGINT)' => sub { check_shutdown('INT') };
subtest 'SIGTERM'        => sub { check_shutdown('TERM') };

done_testing;
