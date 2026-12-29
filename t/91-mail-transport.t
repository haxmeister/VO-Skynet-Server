use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use Linux::Event::Loop;
use Linux::Event::Kernel::Timer;
use Skynet::Mail;

is(system($^X, '-c', 'tools/skynet-mail-test'), 0, 'mail test tool compiles');

my $loop = Linux::Event::Loop->new;
my $dir = tempdir(CLEANUP => 1);
my $params = { kind => 'test', to => 'test@example.org' };

sub wait_until ($condition, $seconds = 3) {
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + $seconds;
    until ($condition->()) {
        return 0 if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $loop->run_once(20);
    }
    return 1;
}

# This fake sendmail reads the entire message, delays, and saves it locally.
# No real SMTP command or network access is used in these tests.
my $mail = Skynet::Mail->new(
    loop => $loop,
    command => [$^X, '-e', '
        binmode STDIN;
        local $/;
        my $message = <STDIN>;
        select undef, undef, undef, 0.2;
        open my $out, ">:raw", $ARGV[0] or die $!;
        print {$out} $message;
        close $out or die $!;
    ', "$dir/message"],
);
my @replies;
my $ticked = 0;
my $timer = Linux::Event::Kernel::Timer->new(
    loop => $loop, after => 0.02, on_timer => sub ($timer) { $ticked++ },
);
$mail->send($params, sub ($reply) { push @replies, [$reply, $ticked] });
is(scalar @replies, 0, 'send returns before the child finishes');
is($mail->pending_count, 1, 'job pending');
ok(wait_until(sub { @replies }), 'mail callback arrived');
is_deeply($replies[0][0], { ok => 1 }, 'exit zero means accepted');
ok($replies[0][1], 'loop timer ran during mail delivery');
is($mail->pending_count, 0, 'completed job removed');
open my $file, '<:raw', "$dir/message" or die $!;
my $message = do { local $/; <$file> };
close $file;
like($message, qr/To: <test\@example\.org>/, 'recipient sent on stdin');
like($message, qr/--skynet_multipart_alternative--\r\n\z/, 'full MIME message received');

my $failing = Skynet::Mail->new(
    loop => $loop, command => [$^X, '-e', 'while (<STDIN>) {} exit 1'],
);
my @failed;
$failing->send($params, sub ($reply) { push @failed, $reply });
ok(wait_until(sub { @failed }), 'failed sender callback arrived');
is_deeply($failed[0], { ok => 0, error => 'Mail delivery failed' }, 'failure is generic');
is($failing->pending_count, 0, 'failure releases job');

my $missing = Skynet::Mail->new(loop => $loop, command => ["$dir/no-such-program"]);
my @missing;
$missing->send($params, sub ($reply) { push @missing, $reply });
ok(wait_until(sub { @missing }), 'missing program reported');
ok(!$missing[0]{ok}, 'missing sender failed');
is($missing->pending_count, 0, 'spawn failure releases job');

my $slow = Skynet::Mail->new(
    loop => $loop, timeout => 0.1,
    command => [$^X, '-e', 'while (<STDIN>) {} sleep 10'],
);
my @slow;
$slow->send($params, sub ($reply) { push @slow, $reply });
ok(wait_until(sub { @slow }), 'timeout callback arrived');
is_deeply($slow[0], { ok => 0, error => 'Mail delivery timed out' }, 'timeout is reported');
is($slow->pending_count, 0, 'timed-out sender released after exit');
$loop->run_for(0.15);
is(scalar @slow, 1, 'timeout callback runs once');

my $busy = Skynet::Mail->new(
    loop => $loop, timeout => 0.15,
    command => [$^X, '-e', 'while (<STDIN>) {} sleep 10'],
);
my @busy;
$busy->send($params, sub ($reply) { push @busy, $reply }) for 1..5;
is($busy->pending_count, 4, 'bounded active mail jobs');
is_deeply($busy[0], { ok => 0, error => 'Mail service busy' }, 'extra job rejected');
ok(wait_until(sub { @busy == 5 }), 'all active jobs completed');
is($busy->pending_count, 0, 'no pending jobs left');
is(scalar @busy, 5, 'exactly one reply per request');

done_testing;
