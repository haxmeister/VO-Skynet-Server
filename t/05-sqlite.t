use v5.36;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/lib";
use Skynet::TestWire qw(frame_message has_frames take_message);
use File::Temp qw(tempdir);
use IO::Socket::INET;
use IO::Select;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use Skynet::Server;
use Skynet::Protocol;

my $directory = tempdir(CLEANUP => 1);
my $path = "$directory/skynet.sqlite3";
my $server = Skynet::Server->new(port => 0, database_path => $path);
my $port = $server->start;
ok(-f $path, 'SQLite file exists when server starts listening');
ok(!exists $INC{'DBI.pm'}, 'server did not load DBI');
ok(!exists $INC{'DBD/SQLite.pm'}, 'server did not load SQLite');
ok(!exists $INC{'Crypt/Argon2.pm'}, 'server did not load password hashing library');

# Pump asynchronous requests until a condition is met or the deadline expires.
sub wait_until ($condition) {
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 4;
    while (!$condition->()) {
        return 0 if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $server->loop->run_once(20);
    }
    return 1;
}

# Perform a single worker request and wait for its result.
sub request ($operation) {
    my $reply;
    $server->database->request($operation, {}, sub ($result) { $reply = $result });
    ok(wait_until(sub { $reply }), "$operation completed") or BAIL_OUT('Worker did not reply');
    return $reply;
}

is_deeply(request('system.counter_read'), { ok => 1, result => { value => 0 } },
    'new database starts with zero');
my @replies;
for (1..20) {
    $server->database->request('system.counter_increment', {}, sub ($reply) {
        push @replies, $reply;
    });
}
ok(wait_until(sub { @replies == 20 }), 'queued writes all finished');
is_deeply([map { $_->{ok} } @replies], [(1) x 20], 'every write succeeded');
is_deeply([map { $_->{result}{value} } @replies], [1..20], 'updates are serialized');
is(request('system.counter_read')->{result}{value}, 20, 'read sees committed writes');

# Only the test opens an extra SQLite connection to inspect and lock the file.
require DBI;
my $inspect = DBI->connect("dbi:SQLite:dbname=$path", '', '', {
    RaiseError => 1, PrintError => 0, AutoCommit => 1,
});
is(lc($inspect->selectrow_array('PRAGMA journal_mode')), 'wal', 'database uses WAL');
is($inspect->selectrow_array('PRAGMA user_version'), 15, 'schema version recorded');
is($inspect->selectrow_array('PRAGMA application_id'), 0x534B594E, 'Skynet database marker recorded');

# Hold a real write lock while the server receives a database RPC and a ping.
$inspect->do('BEGIN IMMEDIATE');
my $peer = IO::Socket::INET->new(
    PeerAddr => '127.0.0.1', PeerPort => $port, Proto => 'tcp', Timeout => 3,
) or BAIL_OUT("Could not connect: $!");
my $select = IO::Select->new($peer);
my $input = '';
syswrite($peer, frame_message({ action => "system.counter_increment" }) . frame_message({ action => "system.ping" }));
ok(wait_until(sub {
    if ($select->can_read(0)) {
        my $n = sysread($peer, my $bytes, 4096);
        $input .= $bytes if $n;
    }
    return has_frames($input, 2);
}), 'server and locked SQLite worker both answered');
my @messages = map { take_message(\$input) } 1..2;
is_deeply($messages[0], { action => 'system.pong' }, 'network ping bypasses locked SQLite write');
is_deeply($messages[1], { action => 'system.counter_increment_result', ok => 0,
    error => 'Database operation failed' }, 'lock failure returned without exposing SQL errors');
close $peer;
$inspect->do('ROLLBACK');
$inspect->disconnect;
is(request('system.counter_read')->{result}{value}, 20, 'failed write did not change counter');
is(request('system.counter_increment')->{result}{value}, 21, 'worker recovers after lock is released');

my $pid = $server->database->pid;
$server->stop;
ok(!kill(0, $pid), 'worker closed and reaped');
$server = Skynet::Server->new(port => 0, database_path => $path);
ok($server->start, 'server restarts with same database');
is(request('system.counter_read')->{result}{value}, 21, 'value survives server and worker restart');
$server->stop;

# Reject an existing unrelated database rather than altering its schema.
my $other = "$directory/other.sqlite3";
my $foreign = DBI->connect("dbi:SQLite:dbname=$other", '', '', { RaiseError => 1 });
$foreign->do('CREATE TABLE original_data (value TEXT)');
$foreign->do(q{INSERT INTO original_data VALUES ('keep me')});
$foreign->disconnect;
my $bad = Skynet::Server->new(port => 0, database_path => $other);
ok(!eval { $bad->start; 1 }, 'unrelated database rejected at startup');
ok(!defined $bad->port, 'failed initialization never opens listener');
ok(!defined $bad->database, 'failed worker cleaned up');
$foreign = DBI->connect("dbi:SQLite:dbname=$other", '', '', { RaiseError => 1 });
is($foreign->selectrow_array('SELECT value FROM original_data'), 'keep me', 'unrelated data unchanged');
is($foreign->selectrow_array('PRAGMA user_version'), 0, 'unrelated schema version unchanged');
is(lc($foreign->selectrow_array('PRAGMA journal_mode')), 'delete', 'unrelated journal mode unchanged');
$foreign->disconnect;
$bad->stop;

done_testing;
