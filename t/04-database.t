use v5.36;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/lib";
use Skynet::TestWire qw(frame_message has_frames take_message);
use POSIX qw(SIGKILL);
use IO::Socket::INET;
use IO::Select;
use File::Temp qw(tempfile tempdir);
use Skynet::Server;
use Skynet::Protocol;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use Linux::Event::Loop;
use Skynet::Database;

# Pump asynchronous work until the test condition holds or the deadline expires.
sub wait_until ($loop, $condition, $seconds = 3) {
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + $seconds;
    while (!$condition->()) {
        return 0 if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $loop->run_once(20);
    }
    return 1;
}

my $loop = Linux::Event::Loop->new;
my $directory = tempdir(CLEANUP => 1);
my $db = Skynet::Database->new(loop => $loop, database_path => "$directory/test.sqlite3");
ok($db->available, 'worker started');
isnt($db->pid, $$, 'worker runs in another process');
my (%result, %called);
for my $i (1..64) {
    $db->request('system.ping', { echo => $i }, sub ($reply) {
        $result{$i} = $reply;
        $called{$i}++;
    });
}
is($db->pending_count, 64, 'concurrent requests retain independent callbacks');
is(scalar keys %result, 0, 'successful requests do not call back synchronously');
ok(wait_until($loop, sub { keys(%result) == 64 }), 'all replies arrived');
is($db->pending_count, 0, 'all pending entries removed');
is_deeply([map { $result{$_}{result}{echo} } 1..64], [1..64], 'responses match request IDs');
is_deeply([map { $called{$_} } 1..64], [(1) x 64], 'callbacks run exactly once');
is($result{1}{result}{pid}, $db->pid, 'real worker handled request');

my $unknown;
$db->request('no.such.operation', {}, sub ($reply) { $unknown = $reply });
ok(wait_until($loop, sub { $unknown }), 'unknown operation returned');
is($unknown->{ok}, 0, 'unknown operation failed');
is($unknown->{error}, 'Unknown operation', 'error propagated');

my $pid = $db->pid;
$db->shutdown;
ok(!$db->available, 'worker unavailable after shutdown');
ok(!kill(0, $pid), 'worker reaped');
$db->shutdown;
pass('repeat shutdown is harmless');

# A deliberately slow external worker allows deterministic timeout testing.
my $slow = Skynet::Database->new(
    loop => $loop, timeout => 0.05,
    command => [$^X, '-e', '
        $|=1;
        while (<STDIN>) {
            select undef, undef, undef, 0.2;
            print qq({"id":1,"ok":1,"result":{}}\n);
        }
    '],
);
my @late;
$slow->request('system.ping', {}, sub ($reply) { push @late, $reply });
ok(wait_until($loop, sub { @late }), 'timeout callback fired');
is($late[0]{error}, 'Database request timed out', 'timeout returned as error');
$loop->run_for(0.35);
is(scalar @late, 1, 'late response does not invoke callback twice');
is($slow->pending_count, 0, 'timeout releases pending callback');
$slow->shutdown;

# A timed-out write can still settle a committed change after the caller is gone.
my $settlement_worker = Skynet::Database->new(
    loop => $loop, timeout => 0.05,
    command => [$^X, '-e', '
        $|=1;
        while (<STDIN>) {
            select undef, undef, undef, 0.2;
            print qq({"id":1,"ok":1,"result":{}}\n);
        }
    '],
);
my (@timed_out, @settled);
$settlement_worker->request('test.write', {}, sub ($reply) { push @timed_out, $reply },
    sub ($reply, $confirmed) { push @settled, [$reply, $confirmed] });
ok(wait_until($loop, sub { @timed_out }), 'write caller times out');
is($timed_out[0]{error}, 'Database request timed out', 'caller sees timeout');
is(scalar @settled, 0, 'write is not falsely settled on timeout');
is($settlement_worker->pending_count, 1, 'unsettled write still counts toward pending limit');
ok(wait_until($loop, sub { @settled }), 'late worker response settles write');
is_deeply($settled[0], [{ ok => 1, result => {} }, 1], 'actual confirmed outcome delivered');
is(scalar @timed_out, 1, 'ordinary callback is never repeated');
is($settlement_worker->pending_count, 0, 'settlement releases pending entry');
$settlement_worker->shutdown;

# Kill a deliberately waiting worker while two requests are outstanding.
my $dead = Skynet::Database->new(
    loop => $loop, command => [$^X, '-e', 'while (<STDIN>) { sleep 10 }'],
);
my @failed;
my @unknown_outcome;
$dead->request('system.ping', {}, sub ($reply) { push @failed, $reply },
    sub ($reply, $confirmed) { push @unknown_outcome, [$reply, $confirmed] });
$dead->request('system.ping', {}, sub ($reply) { push @failed, $reply });
kill SIGKILL, $dead->pid or die "Could not stop test worker: $!";
ok(wait_until($loop, sub { @failed == 2 }), 'worker exit fails outstanding requests');
is_deeply([map { $_->{ok} } @failed], [0,0], 'both receive errors');
is($dead->pending_count, 0, 'worker failure clears callbacks');
is(scalar @unknown_outcome, 1, 'worker failure settles outstanding write');
is($unknown_outcome[0][1], 0, 'lost worker outcome is unconfirmed');
ok(!$dead->available, 'worker rejects further operations');
my $rejected;
$dead->request('system.ping', {}, sub ($reply) { $rejected = $reply });
is($rejected->{ok}, 0, 'unavailable worker reports an immediate error');
$dead->shutdown;

# A slow database response must not delay ordinary network RPCs.
my ($fixture, $worker_path) = tempfile(UNLINK => 1);
print {$fixture} <<'WORKER';
use JSON::PP;
$| = 1;
while (<STDIN>) {
    my $request = decode_json($_);
    select undef, undef, undef, 0.3 if $request->{id} != 1;
    print encode_json({ id => $request->{id}, ok => 1, result => {} }), "\n";
}
WORKER
close $fixture;
my $server = Skynet::Server->new(port => 0, worker => $worker_path, database_path => "$directory/unused.sqlite3");
my $port = $server->start;
my $peer = IO::Socket::INET->new(
    PeerAddr => '127.0.0.1', PeerPort => $port, Proto => 'tcp', Timeout => 3,
) or die "Could not connect: $!";
my $select = IO::Select->new($peer);
my $input = '';
syswrite($peer, frame_message({ action => "system.database_ping" }) . frame_message({ action => "system.ping" }));
ok(wait_until($server->loop, sub {
    if ($select->can_read(0)) {
        my $n = sysread($peer, my $bytes, 4096);
        $input .= $bytes if $n;
    }
    return has_frames($input, 2);
}), 'network and worker replies both arrive');
my @actions = map { take_message(\$input)->{action} } 1..2;
is_deeply(\@actions, ['system.pong', 'system.database_pong'],
    'network ping bypasses slow database worker');
close $peer;
$server->stop;

done_testing;
