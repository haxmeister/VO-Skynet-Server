use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use DBI;
use Skynet::Database::Account;
use Skynet::Database::Alliance;
use Skynet::Database::Worker;

my $directory = tempdir(CLEANUP => 1);
my $path = "$directory/version3.sqlite3";
my $dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1, PrintError => 0 });
$dbh->do('PRAGMA foreign_keys = ON');
$dbh->do('CREATE TABLE development_counter (id INTEGER PRIMARY KEY, value INTEGER NOT NULL)');
$dbh->do('INSERT INTO development_counter VALUES (1, 42)');
Skynet::Database::Account->create_schema($dbh);
Skynet::Database::Alliance->create_schema($dbh);
$dbh->do(q{INSERT INTO players (id, username, password_hash) VALUES (1, 'legacy', 'test-only')});
$dbh->do(q{INSERT INTO characters (id, player_id, name) VALUES (10, 1, 'Founder'), (11, 1, 'Member'), (12, 1, 'Invitee')});
$dbh->do(q{INSERT INTO alliances (id, name, admin_character_id) VALUES (5, 'ITO', 10)});
$dbh->do('UPDATE characters SET alliance_id = 5 WHERE id IN (10, 11)');
$dbh->do('INSERT INTO alliance_invitations (id, alliance_id, character_id, invited_by) VALUES (8, 5, 12, 10)');
$dbh->do('PRAGMA application_id = 0x534B594E');
$dbh->do('PRAGMA user_version = 3');
$dbh->disconnect;

my $worker = Skynet::Database::Worker->new($path);
my $sequence = 0;

# Execute the real worker operation using an existing character's trusted identity.
sub request ($operation, $character_id, %fields) {
    return $worker->execute({
        id => ++$sequence, operation => $operation,
        params => { player_id => 1, character_id => $character_id, %fields },
    });
}

my $founder = request('alliance.status', 10)->{result};
is($founder->{alliance}{name}, 'ITO', 'existing alliance preserved');
is_deeply($founder->{members}, [
    { id => 10, name => 'Founder', role => 'administrator', permissions => ['asteroid_read', 'asteroid_write', 'invite', 'presence_read', 'sighting_receive', 'sighting_report', 'standing_read', 'standing_write', 'warranty_write'] },
    { id => 11, name => 'Member', role => 'member', permissions => ['asteroid_read', 'asteroid_write', 'presence_read', 'sighting_receive', 'sighting_report', 'standing_read'] },
], 'existing member and administrator preserved with safe permission defaults');
is_deeply(request('alliance.invitations', 12)->{result}{invitations}, [
    { id => 8, alliance_id => 5, alliance_name => 'ITO', invited_by => 'Founder' },
], 'existing invitation preserved');
is(request('system.counter_read', 10)->{result}{value}, 42, 'existing counter preserved');
ok(request('alliance.permission_grant', 10, target_character_id => 11, permission => 'invite')->{ok}, 'migrated administrator can grant');
$worker->close;

$dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1, PrintError => 0 });
is($dbh->selectrow_array('PRAGMA user_version'), 20, 'v3 database upgraded to 20');
is($dbh->selectrow_array('SELECT count(*) FROM alliance_permissions'), 7, 'default and delegated grants committed');
is_deeply($dbh->selectall_arrayref('PRAGMA foreign_key_check'), [], 'migration preserves foreign key integrity');
$dbh->disconnect;
done_testing;
