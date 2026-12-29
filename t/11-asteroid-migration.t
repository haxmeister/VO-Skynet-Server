use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use DBI;
use Skynet::Database::Worker;

my $dir = tempdir(CLEANUP => 1);
my $path = "$dir/v5.sqlite3";

# Construct the actual version 5 schema with legacy rows and alliance membership.
my $db = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1, PrintError => 0 });
$db->do('PRAGMA foreign_keys = ON');
$db->do('CREATE TABLE development_counter (id INTEGER PRIMARY KEY, value INTEGER NOT NULL)');
$db->do('INSERT INTO development_counter VALUES (1, 17)');
Skynet::Database::Account->create_schema($db);
Skynet::Database::Alliance->create_schema($db);
Skynet::Database::Alliance->create_permissions_schema($db);
$db->do(q{INSERT INTO players (id, username, password_hash) VALUES (1, 'pilot', 'test-only')});
$db->do(q{INSERT INTO characters (id, player_id, name) VALUES (1, 1, 'First'), (2, 1, 'Second')});
$db->do(q{INSERT INTO alliances (id, name, admin_character_id) VALUES (1, 'ITO', 1), (2, 'Other', 2)});
$db->do('UPDATE characters SET alliance_id = id');
$db->do(q{
    CREATE TABLE flyboy_asteroids (
        sector INTEGER NOT NULL CHECK (sector > 0),
        object_id INTEGER NOT NULL CHECK (object_id > 0),
        PRIMARY KEY (sector, object_id)
    ) WITHOUT ROWID
});
$db->do(q{
    CREATE TABLE flyboy_ores (
        sector INTEGER NOT NULL,
        object_id INTEGER NOT NULL,
        ore TEXT NOT NULL,
        percentage REAL NOT NULL CHECK (percentage BETWEEN 0 AND 100),
        PRIMARY KEY (sector, object_id, ore),
        FOREIGN KEY (sector, object_id) REFERENCES flyboy_asteroids (sector, object_id)
    ) WITHOUT ROWID
});
$db->do(q{CREATE INDEX flyboy_ore_search ON flyboy_ores (ore, percentage DESC, sector, object_id)});
$db->do('INSERT INTO flyboy_asteroids VALUES (5, 1), (5, 2), (6, 1)');
$db->do(q{INSERT INTO flyboy_ores VALUES (5, 1, 'Xithricite', 77.5), (5, 1, 'Aquean', 10), (6, 1, 'Sammic', 0.5)});
$db->do('PRAGMA application_id = 0x534B594E');
$db->do('PRAGMA user_version = 5');
$db->disconnect;

my $worker = Skynet::Database::Worker->new($path);
my $sequence = 0;

# Exercise public search through the same worker operation used by network RPC.
sub search (%params) {
    return $worker->execute({ id => ++$sequence, operation => 'asteroid.search', params => \%params });
}
my $result = search(sector => 5);
is_deeply($result->{result}{asteroids}, [
    { sector => 5, object_id => 1, ores => { Xithricite => 77.5, Aquean => 10 } },
    { sector => 5, object_id => 2, ores => {} },
], 'migration keeps old scans and asteroids without recorded ore');
is($result->{result}{scope}, 'public', 'historical records are ordinary public data');
ok(!exists($result->{result}{source}), 'no separate source-specific public search');
is_deeply(search(ore => 'Sammic')->{result}{asteroids}, [
    { sector => 6, object_id => 1, ores => { Sammic => 0.5 } },
], 'migration preserves numeric percentages');

# Inspect the migrated database, then simulate a later update and independent private discoveries.
$db = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1, PrintError => 0 });
$db->do('PRAGMA foreign_keys = ON');
is($db->selectrow_array('PRAGMA user_version'), 15, 'version 5 upgraded to version 15');
is($db->selectrow_array("SELECT count(*) FROM sqlite_master WHERE name IN ('flyboy_asteroids', 'flyboy_ores')"), 0,
    'legacy tables removed');
is($db->selectrow_array('SELECT count(*) FROM asteroids WHERE alliance_id IS NULL'), 3, 'all old asteroids public');
is($db->selectrow_array('SELECT count(*) FROM asteroid_ores'), 3, 'all recorded ore values migrated');
is($db->selectrow_array('SELECT value FROM development_counter'), 17, 'counter retained');
is($db->selectrow_array('SELECT count(*) FROM alliances'), 2, 'alliances retained');
ok(!eval { $db->do('INSERT INTO asteroids (sector, object_id) VALUES (5, 1)'); 1 },
    'public identity unique even with NULL alliance');
my ($id) = $db->selectrow_array('SELECT id FROM asteroids WHERE sector = 5 AND object_id = 1 AND alliance_id IS NULL');
$db->do(q{UPDATE asteroid_ores SET percentage = 95 WHERE asteroid_id = ? AND ore = 'Xithricite'}, undef, $id);
$db->do('INSERT INTO asteroids (sector, object_id) VALUES (5, 3)');
my $public = $db->sqlite_last_insert_rowid;
$db->do(q{INSERT INTO asteroid_ores VALUES (?, 'Xithricite', 97)}, undef, $public);
is_deeply(search(ore => 'Xithricite', minimum => 80)->{result}{asteroids}, [
    { sector => 5, object_id => 3, ores => { Xithricite => 97 } },
    { sector => 5, object_id => 1, ores => { Xithricite => 95, Aquean => 10 } },
], 'new and updated public records use one search');

for my $alliance (1, 2) {
    $db->do('INSERT INTO asteroids (sector, object_id, alliance_id) VALUES (5, 4, ?)', undef, $alliance);
    my $private = $db->sqlite_last_insert_rowid;
    $db->do(q{INSERT INTO asteroid_ores VALUES (?, 'Xithricite', 100)}, undef, $private);
}
ok(!eval { $db->do('INSERT INTO asteroids (sector, object_id, alliance_id) VALUES (5, 4, 1)'); 1 },
    'a private key is unique within one alliance');
is($db->selectrow_array('SELECT count(*) FROM asteroids WHERE sector = 5 AND object_id = 4'), 2,
    'different alliances can independently know the same asteroid');
is_deeply(search(ore => 'Xithricite', minimum => 100)->{result}{asteroids}, [],
    'public ore search never reveals private composition');
is(scalar @{ search(sector => 5)->{result}{asteroids} }, 3, 'public sector search never reveals private locations');
is_deeply(search(system => 'Sol II', ore => 'Xithricite', minimum => 100)->{result}{asteroids}, [],
    'public system search never reveals private composition');
is_deeply(search(system => 'Sol II', ore => 'Xithricite', minimum => 100, group_by => 'sector')->{result}{groups}, [],
    'grouped search does not reveal private records');
is_deeply(search(group_by => 'system')->{result}{groups}, [
    { system_id => 1, name => 'Sol II', count => 4 },
], 'public summary excludes private asteroids from counts');

is_deeply(search(sector => 5, ore => 'Xithricite', minimum => 100, alliance_id => 1)->{result}{asteroids}, [],
    'client-supplied alliance ID does not grant private access');
ok(!eval { $db->do('INSERT INTO asteroids (sector, object_id, alliance_id) VALUES (5, 5, 999)'); 1 },
    'alliance owner must exist');
is_deeply($db->selectall_arrayref('PRAGMA foreign_key_check'), [], 'migration preserves foreign keys');
$db->disconnect;
$worker->close;
done_testing;
