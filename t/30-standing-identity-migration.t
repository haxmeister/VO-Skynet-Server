use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use Skynet::Database::Worker;

my $dir = tempdir(CLEANUP => 1);
my $path = "$dir/standings.sqlite3";
my $worker = Skynet::Database::Worker->new($path);
my $db = $worker->{dbh};
$db->do(q{INSERT INTO players (id, username, password_hash) VALUES (1, 'Owner', 'unused')});
$db->do(q{INSERT INTO characters (id, player_id, name, vo_character_id) VALUES
    (1, 1, 'Leader', 123), (2, 1, 'Visiting Pilot', 456), (3, 1, 'Other Leader', 789)});
$db->do(q{INSERT INTO alliances (id, name, admin_character_id) VALUES (1, 'One', 1), (2, 'Two', 3)});
$db->do('UPDATE characters SET alliance_id = 1 WHERE id IN (1, 2)');
$db->do('UPDATE characters SET alliance_id = 2 WHERE id = 3');
$db->do(q{INSERT INTO alliance_permissions (alliance_id, character_id, permission)
    VALUES (1, 2, 'standing_read')});

# Reconstruct the actual standings table present in version 20, with
# a name-only standing and an active warranty. Neither may be applied
# to a new character merely because the names match.
$db->do('DROP TABLE alliance_standings');
$db->do('ALTER TABLE alliances DROP COLUMN standing_revision');
Skynet::Database::Standing->create_schema($db);
Skynet::Database::Standing->migrate_v10($db);
$db->do(q{INSERT INTO alliance_standings (alliance_id, name, standing, note, warranty_expires_at)
    VALUES (1, 'Visiting Pilot', 'kos', 'Old test record', ?)}, undef, time + 3600);
$db->do('UPDATE alliances SET standing_revision = 17 WHERE id = 1');
$db->do('ALTER TABLE characters DROP COLUMN faction_id');
$db->do('ALTER TABLE characters DROP COLUMN guild_tag');
$db->do('DROP TABLE alliance_asteroid_offers');
$db->do('PRAGMA user_version = 20');
$worker->close;

$worker = Skynet::Database::Worker->new($path);
$db = $worker->{dbh};
is($db->selectrow_array('PRAGMA user_version'), 23, 'direct v20 upgrade');
is($db->selectrow_array('SELECT count(*) FROM alliance_standings'), 0, 'old test records cleared');
is($db->selectrow_array('SELECT standing_revision FROM alliances WHERE id = 1'), 18, 'old cache invalidated');
is($db->selectrow_array('SELECT standing_revision FROM alliances WHERE id = 2'), 0, 'empty alliance unchanged');
is($db->selectrow_array('SELECT alliance_id FROM characters WHERE vo_character_id = 456'), 1,
    'linked character and membership retained');
is($db->selectrow_array('SELECT count(*) FROM alliance_permissions WHERE character_id = 2 AND permission = ?', undef, 'standing_read'),
    1, 'permission grant retained');
my %scope = (player_id => 1, character_id => 1, alliance_id => 1);
my $standing = $worker->{standings};
is($standing->get({ %scope, vo_character_id => 456 })->{result}{record}, undef, 'no identity guessed from name');
ok($standing->set({ %scope, vo_character_id => 456, name => 'Visiting Pilot',
    standing => 'ally', note => 'New test record' })->{ok}, 'new ID-based standing');
ok($standing->warranty_grant({ %scope, vo_character_id => 456, name => 'Visiting Pilot',
    duration_seconds => 60 })->{ok}, 'new ID-based warranty');
my $record = $standing->get({ %scope, vo_character_id => 456 })->{result}{record};
is_deeply($db->selectall_arrayref('PRAGMA foreign_key_check'), [], 'database relationships valid');
$worker->close;

$worker = Skynet::Database::Worker->new($path);
is_deeply($worker->{standings}->get({ %scope, vo_character_id => 456 })->{result}{record}, $record,
    'new records survive restart without repeating migration');
$worker->close;
done_testing;
