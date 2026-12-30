use v5.36;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/lib";
use Skynet::TestWire qw(frame_message has_frame take_message);
use File::Temp qw(tempdir);
use IO::Socket::INET;
use IO::Select;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use DBI;
use Skynet::Database::Worker;
use Skynet::Protocol;
use Skynet::Server;

my $dir = tempdir(CLEANUP => 1);
my $database = "$dir/skynet.sqlite3";
my $staging = "$dir/flyboy.sqlite3";

# Make a small version 4 database with an existing counter and account.
my $old = DBI->connect("dbi:SQLite:dbname=$database", '', '', { RaiseError => 1, PrintError => 0 });
$old->do('CREATE TABLE development_counter (id INTEGER PRIMARY KEY, value INTEGER NOT NULL)');
$old->do('INSERT INTO development_counter VALUES (1, 42)');
Skynet::Database::Account->create_schema($old);
Skynet::Database::Alliance->create_schema($old);
Skynet::Database::Alliance->create_permissions_schema($old);
$old->do(q{INSERT INTO players (id, username, password_hash) VALUES (1, 'pilot', 'test-only')});
$old->do('PRAGMA application_id = 0x534B594E');
$old->do('PRAGMA user_version = 4');
$old->disconnect;

# Build the same staging table shape as the offline converter.
sub staging_db ($path) {
    my $db = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1, PrintError => 0 });
    $db->do('CREATE TABLE roids (sector INTEGER, objectId INTEGER, '
        . join(', ', map { "$_ REAL" } grep { $_ ne 'Sammic' } Skynet::Protocol::ore_types())
        . ', Sammic TEXT, PRIMARY KEY (sector, objectId))');
    return $db;
}
my $source = staging_db($staging);
my $insert = $source->prepare(
    'INSERT INTO roids (sector, objectId, Xithricite, Aquean, Sammic) VALUES (?, ?, ?, ?, ?)'
);
for my $id (1..55) {
    $insert->execute(5, $id, 80 + ($id % 3), undef, undef);
}
$insert->execute(6, 1, 99.5, 0.5, undef);
$insert->execute(6, 2, undef, 67.1, '0.5');
$insert->execute(6, 3, undef, undef, undef);
# Make neighbors on either side of the first system boundary.
$insert->execute(256, 1, undef, 100, undef);
$insert->execute(257, 1, undef, 100, undef);
$source->disconnect;

# Read a file exactly as bytes to verify that import never changes its source.
sub bytes ($path) {
    open my $fh, '<:raw', $path or die $!;
    return do { local $/; <$fh> };
}
my $original = bytes($staging);
my $worker = Skynet::Database::Worker->new($database);
my $bad_source = staging_db("$dir/bad.sqlite3");
$bad_source->do('INSERT INTO roids (sector, objectId, Aquean) VALUES (1, 1, 90), (1, 2, 101)');
$bad_source->disconnect;
ok(!eval { $worker->import_flyboy("$dir/bad.sqlite3"); 1 }, 'invalid staging row rejects whole import');
like($@, qr/Invalid Flyboy ore percentage/, 'invalid percentage diagnostic');
is_deeply($worker->execute({ id => 1, operation => 'asteroid.search', params => { sector => 1 } })->{result}{asteroids},
    [], 'no partial data after invalid import');
$worker->close;

# Invoke the real offline worker executable just as the administrator will.
open my $pipe, '-|', $^X, 'bin/skynet-db-worker', '--database', $database, '--import-flyboy', $staging
    or BAIL_OUT("Could not launch import: $!");
my $output = do { local $/; <$pipe> };
ok(close($pipe), 'offline import command succeeds');
like($output, qr/Imported 60 asteroids and 61 ore percentages/, 'reports row and percentage counts');
is(bytes($staging), $original, 'source staging file unchanged');
$worker = Skynet::Database::Worker->new($database);
ok(!eval { $worker->import_flyboy($staging); 1 }, 'refuses a second import');
like($@, qr/Public asteroid data already exists/, 'repeat import diagnostic');
$worker->close;

my $server = Skynet::Server->new(port => 0, database_path => $database);
my $port = $server->start;
my $peer = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $port,
    Proto => 'tcp', Timeout => 3) or BAIL_OUT("Cannot connect: $!");
my $select = IO::Select->new($peer);
my $input = '';

# Submit an RPC over TCP and wait for one complete reply from the event loop.
sub rpc ($action, %fields) {
    my $message = frame_message({ action => $action, %fields });
    syswrite($peer, $message) == length($message) or BAIL_OUT('Could not send RPC');
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 4;
    until (has_frame($input)) {
        BAIL_OUT('RPC did not finish') if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $server->loop->run_once(20);
        if ($select->can_read(0)) {
            my $n = sysread($peer, my $chunk, 65536);
            BAIL_OUT('Connection closed') unless $n;
            $input .= $chunk;
        }
    }
    return take_message(\$input);
}
my $page = rpc('asteroid.search', ore => 'Xithricite', minimum => 80);
is($page->{action}, 'asteroid.search_result', 'public RPC returns matching action');
ok($page->{ok}, 'search works without login');
is($page->{scope}, 'public', 'records are ordinary public data');
is(scalar @{ $page->{asteroids} }, 50, 'bounded first page');
is($page->{next_offset}, 50, 'next page offset provided');
is_deeply($page->{asteroids}[0], { sector => 6, object_id => 1, ores => { Xithricite => 99.5, Aquean => 0.5 } },
    'richest result first and all recorded ores returned');
my $next = rpc('asteroid.search', ore => 'Xithricite', minimum => 80, offset => $page->{next_offset});
is(scalar @{ $next->{asteroids} }, 6, 'remaining results on second page');
ok(!defined $next->{next_offset}, 'last page has no continuation');
my %seen;
$seen{$_->{sector} . ':' . $_->{object_id}}++ for @{ $page->{asteroids} }, @{ $next->{asteroids} };
is(scalar keys %seen, 56, 'pages do not overlap or omit equal percentages');
ok(!(grep { $_ != 1 } values %seen), 'every matching asteroid listed once');
is_deeply(rpc('asteroid.search', sector => 6)->{asteroids}, [
    { sector => 6, object_id => 1, ores => { Aquean => 0.5, Xithricite => 99.5 } },
    { sector => 6, object_id => 2, ores => { Aquean => 67.1, Sammic => 0.5 } },
    { sector => 6, object_id => 3, ores => {} },
], 'sector search keeps empty records and converts Sammic to numeric percentage');
is_deeply(rpc('asteroid.search', sector => 'Sol II F-1')->{asteroids},
    rpc('asteroid.search', sector => 6)->{asteroids}, 'named location searches the same numeric sector');
is_deeply(rpc('asteroid.search', sector => 'solii-f1', ore => 'Xithricite', minimum => 99)->{asteroids},
    [$page->{asteroids}[0]], 'old-style name, ore and minimum can be combined');
is_deeply(rpc('asteroid.search', sector => 6, ore => 'Xithricite', minimum => 99)->{asteroids},
    [$page->{asteroids}[0]], 'combined filters work');
is_deeply(rpc('asteroid.search', sector => 6, ore => 'Xithricite', minimum => 100)->{asteroids}, [],
    'missing values and lower percentages do not match');
is_deeply(rpc('asteroid.search', ore => 'Sammic', minimum => 0.5)->{asteroids}, [
    { sector => 6, object_id => 2, ores => { Aquean => 67.1, Sammic => 0.5 } }
], 'Sammic searchable as a number');
my $system = rpc('asteroid.search', system => 'solii');
ok($system->{ok}, 'whole system search accepts legacy spelling');
is(scalar @{ $system->{asteroids} }, 50, 'system search has bounded first page');
my $rest = rpc('asteroid.search', system => 'Sol II', offset => $system->{next_offset});
is(scalar @{ $rest->{asteroids} }, 9, 'system search pages all sectors');
is($rest->{asteroids}[-1]{sector}, 256, 'includes last sector of system');
ok(!defined($rest->{next_offset}), 'system search ends at system boundary');
is_deeply(rpc('asteroid.search', system => 'Betheshee')->{asteroids}, [
    { sector => 257, object_id => 1, ores => { Aquean => 100 } },
], 'neighboring system starts immediately after boundary');
is_deeply(rpc('asteroid.search', system => 'Sol II', ore => 'Aquean', minimum => 100)->{asteroids}, [
    { sector => 256, object_id => 1, ores => { Aquean => 100 } },
], 'ore filter searches only the requested system');
is_deeply(rpc('asteroid.search', system => 'Odia')->{asteroids}, [], 'known system with no records is empty');
my $systems = rpc('asteroid.search', ore => 'Xithricite', minimum => 80, group_by => 'system');
is($systems->{group_by}, 'system', 'system grouping returned');
is_deeply($systems->{groups}, [
    { system_id => 1, name => 'Sol II', count => 56, best_percentage => 99.5 },
], 'groups count all matching records rather than only first page');
is_deeply(rpc('asteroid.search', system => 'Sol II', ore => 'Xithricite', minimum => 80, group_by => 'sector')->{groups}, [
    { sector => 6, name => 'Sol II F-1', count => 1, best_percentage => 99.5 },
    { sector => 5, name => 'Sol II E-1', count => 55, best_percentage => 82 },
], 'sector grouping ranks the best matching asteroid and counts other matches');
is_deeply(rpc('asteroid.search', group_by => 'system')->{groups}, [
    { system_id => 1, name => 'Sol II', count => 59 },
    { system_id => 2, name => 'Betheshee', count => 1 },
], 'unfiltered system summary counts all public asteroids without an ore maximum');
is_deeply(rpc('asteroid.search', system => 2, group_by => 'sector')->{groups}, [
    { sector => 257, name => 'Betheshee A-1', count => 1 },
], 'numeric system results can be used for drill-down');
is_deeply(rpc('asteroid.search', sector => 6, group_by => 'asteroid')->{asteroids},
    rpc('asteroid.search', sector => 6)->{asteroids}, 'explicit asteroid grouping retains original result shape');

is_deeply(rpc('asteroid.search', sector => 999)->{asteroids}, [], 'unknown sector returns empty results');
is_deeply(rpc('asteroid.search', ore => 'Xithricite', offset => 100)->{asteroids}, [], 'out-of-range page is empty');
for my $query ({}, {sector=>0}, {sector=>'1 OR 1=1'}, {sector=>'Odia Q-1'}, {ore=>'bad'}, {sector=>5, minimum=>10},
               {ore=>'Xithricite', minimum=>101}, {ore=>'Xithricite', minimum=>-1},
               {ore=>'Xithricite', minimum=>[]}, {sector=>5, offset=>-1}, {sector=>undef}, {system=>'Atlantis'}, {system=>[]},
               {system=>undef}, {system=>'Odia', sector=>5597}, {system=>'Odia', minimum=>20}, {group_by=>'invalid'}, {group_by=>undef}, {group_by=>[]}, {group_by=>'asteroid'}) {
    my $reply = rpc('asteroid.search', %$query);
    ok(!$reply->{ok} && $reply->{error}, 'invalid search rejected');
}
is(rpc('system.counter_read')->{value}, 42, 'v4 counter preserved');
is_deeply(rpc('system.ping'), { action => 'system.pong' }, 'server remains responsive');
close $peer;
$server->stop;

my $inspect = DBI->connect("dbi:SQLite:dbname=$database", '', '', { RaiseError => 1, PrintError => 0 });
is($inspect->selectrow_array('PRAGMA user_version'), 17, 'version 4 migrated to version 17');
is($inspect->selectrow_array('SELECT username FROM players WHERE id = 1'), 'pilot', 'existing account preserved');
is($inspect->selectrow_array('SELECT count(*) FROM asteroids'), 60, 'all rows persisted without duplicates');
is($inspect->selectrow_array('SELECT count(*) FROM asteroid_ores'), 61, 'only recorded ore values persisted');
is_deeply($inspect->selectall_arrayref('PRAGMA foreign_key_check'), [], 'ore foreign keys intact');
# Create more than one page of distinct locations, plus a dense first sector.
$inspect->begin_work;
my $add = $inspect->prepare('INSERT INTO asteroids (sector, object_id) VALUES (?, ?)');
$add->execute($_, 1) for 5377 .. 5436;
$add->execute(5377, $_) for 2 .. 70;
$inspect->commit;
$inspect->disconnect;
$worker = Skynet::Database::Worker->new($database);
my $groups = $worker->execute({
    id => 1, operation => 'asteroid.search', params => { system => 'Odia', group_by => 'sector' },
})->{result};
is(scalar @{ $groups->{groups} }, 50, 'group page contains 50 distinct sectors');
is_deeply($groups->{groups}[0], { sector => 5377, name => 'Odia A-1', count => 70 },
    'sector count includes all matching asteroids beyond 50');
is($groups->{next_offset}, 50, 'group page provides continuation');
my $remaining = $worker->execute({
    id => 2, operation => 'asteroid.search',
    params => { system => 'Odia', group_by => 'sector', offset => $groups->{next_offset} },
})->{result};
is(scalar @{ $remaining->{groups} }, 10, 'remaining distinct sectors on second page');
is_deeply([map { $_->{sector} } @{ $groups->{groups} }, @{ $remaining->{groups} }],
    [5377 .. 5436], 'group pages do not skip or repeat locations');
ok(!defined($remaining->{next_offset}), 'last group page has no continuation');
$worker->close;
done_testing;
