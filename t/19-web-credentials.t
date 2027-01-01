use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use DBI;
use Skynet::Database::Account;
use Skynet::Database::Worker;

my $dir = tempdir(CLEANUP => 1);
my $path = "$dir/accounts.sqlite3";
my $game_password = 'disposable game password';
my $web_password = 'different website password';

# Build a version 11 database with a player, character and alliance.
Skynet::Database::Worker->new($path)->close;
my $dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '', {
    RaiseError => 1, PrintError => 0, AutoCommit => 1,
});
$dbh->do('PRAGMA foreign_keys = ON');
my $accounts = Skynet::Database::Account->new($dbh);
my $legacy = $accounts->register({ username => 'Legacy', password => $game_password });
ok($legacy->{ok}, 'legacy game account created');
my $id = $legacy->{result}{player}{id};
my $character = $accounts->login({
    username => 'Legacy', password => $game_password, character_name => 'Legacy Pilot',
})->{result}{character};
my ($old_hash) = $dbh->selectrow_array('SELECT password_hash FROM players WHERE id = ?', undef, $id);
$dbh->do("INSERT INTO alliances (id, name, admin_character_id) VALUES (5, 'ITO', ?)", undef, $character->{id});
$dbh->do('UPDATE characters SET alliance_id = 5 WHERE id = ?', undef, $character->{id});
$dbh->do('DROP TABLE player_web_email');
$dbh->do('DROP TABLE player_web_credentials');
$dbh->do('DROP TABLE player_settings');
$dbh->do('DROP TABLE character_settings');
$dbh->do('DROP INDEX characters_legacy_name');
$dbh->do('ALTER TABLE characters DROP COLUMN retired_at');
$dbh->do('DROP INDEX characters_vo_id');
$dbh->do('ALTER TABLE characters DROP COLUMN vo_character_id');
$dbh->do('DROP TABLE alliance_asteroid_offers');
$dbh->do('PRAGMA user_version = 11');
$dbh->disconnect;

my $worker = Skynet::Database::Worker->new($path);
$dbh = $worker->{dbh};
$accounts = Skynet::Database::Account->new($dbh);
is($dbh->selectrow_array('PRAGMA user_version'), 23, 'version 11 migrated to 23');
is($dbh->selectrow_array('SELECT count(*) FROM player_web_credentials'), 0,
    'migration grants no website ownership to existing game accounts');
is($dbh->selectrow_array('SELECT password_hash FROM players WHERE id = ?', undef, $id),
    $old_hash, 'existing game password hash unchanged');
my $after = $accounts->login({ username => 'Legacy', password => $game_password, character_name => 'Legacy Pilot' });
is($after->{result}{player}{id}, $id, 'existing player ID preserved');
is($after->{result}{character}{id}, $character->{id}, 'existing character ID preserved');
is($after->{result}{character}{alliance_id}, 5, 'existing alliance membership preserved');
is($after->{result}{character}{admin_character_id}, $character->{id}, 'alliance administration preserved');

sub game_login ($username, $password) {
    return $accounts->login({ username => $username, password => $password });
}
sub web_login ($username, $password) {
    return $accounts->login_web({ username => $username, password => $password });
}
sub provision ($player_id, $username, $password) {
    return $accounts->provision_web_credentials({
        player_id => $player_id, username => $username, password => $password,
    });
}
sub managed ($game_username, $game_pass, $web_username, $web_pass) {
    return $accounts->register_managed({
        game_username => $game_username, game_password => $game_pass,
        web_username => $web_username, web_password => $web_pass,
    });
}

ok(game_login('Legacy', $game_password)->{ok}, 'local login accepts unmanaged credentials');
for my $flag (0, '0') {
    is($accounts->login({
        username => 'Legacy', password => $game_password, managed_only => $flag,
    })->{result}{player}{id}, $id, 'false managed-only flag preserves local login');
}
is($accounts->login({
    username => 'Legacy', password => $game_password, managed_only => 1,
})->{error}, 'Invalid username or password', 'public login denies unmanaged credentials');
ok(!web_login('Legacy', $game_password)->{ok}, 'legacy game password grants no website access');
ok(!provision($id, 'Legacy', $game_password)->{ok}, 'cannot use game password for website');
ok(!provision(999, 'Missing', $web_password)->{ok}, 'cannot provision a nonexistent player');
ok(provision($id, 'Legacy', $web_password)->{ok}, 'trusted provisioning for existing player');
is_deeply(web_login('LEGACY', $web_password), {
    ok => 1, result => { player_id => $id, username => 'Legacy' },
}, 'website login is case-insensitive and returns ownership, not hashes or characters');
ok(game_login('Legacy', $game_password)->{ok}, 'game password still works');
is($accounts->login({
    username => 'LEGACY', password => $game_password, managed_only => 1,
})->{result}{player}{id}, $id, 'public login accepts newly provisioned account');
ok(!game_login('Legacy', $web_password)->{ok}, 'website password cannot authenticate game account');
ok(!web_login('Legacy', $game_password)->{ok}, 'game password cannot authenticate website account');
ok(!provision($id, 'Changed', 'replacement website password')->{ok},
    'initial provisioning cannot replace existing website credentials');
ok(web_login('Legacy', $web_password)->{ok}, 'existing website credentials unchanged');
is(web_login('unknown', $web_password)->{error}, web_login('Legacy', 'wrong')->{error},
    'unknown website username and wrong password have the same error');
my ($web_hash) = $dbh->selectrow_array('SELECT password_hash FROM player_web_credentials WHERE player_id = ?', undef, $id);
like($web_hash, qr/^\$argon2id\$/, 'website password uses Argon2id');
isnt($web_hash, $web_password, 'website plaintext not stored');
isnt($web_hash, $old_hash, 'game and website hashes are distinct');

ok(!managed('Equal', 'same password', 'Equal', 'same password')->{ok}, 'managed account requires different passwords');
ok(!managed('Legacy', $game_password, 'NewWeb', $web_password)->{ok}, 'duplicate game username rejected');
ok(!managed('NewGame', $game_password, 'LEGACY', $web_password)->{ok}, 'duplicate website username rejected');
is($dbh->selectrow_array('SELECT count(*) FROM players'), 1, 'failed managed registrations leave no game account behind');
is($dbh->selectrow_array('SELECT count(*) FROM player_web_credentials'), 1, 'failed registration leaves no website account behind');
my $managed = managed('GamePilot', 'another game password', 'WebOwner', 'another website password');
ok($managed->{ok}, 'managed account created atomically');
my $managed_id = $managed->{result}{player_id};
is(game_login('GamePilot', 'another game password')->{result}{player}{id}, $managed_id,
    'different game username authenticates same player');
is(web_login('WebOwner', 'another website password')->{result}{player_id}, $managed_id,
    'different website username authenticates same player');
ok(!game_login('WebOwner', 'another website password')->{ok}, 'website credentials rejected by game login');
ok(!web_login('GamePilot', 'another game password')->{ok}, 'game credentials rejected by website login');

# The normal worker IPC dispatch exposes no website operations to the game server.
for my $operation (qw(account.login_web account.provision_web_credentials account.register_managed)) {
    is_deeply($worker->execute({ id => 1, operation => $operation, params => {} }),
        { id => 1, ok => 0, error => 'Unknown operation' }, "$operation not exposed");
}
$worker->close;

$worker = Skynet::Database::Worker->new($path);
$accounts = Skynet::Database::Account->new($worker->{dbh});
is(web_login('Legacy', $web_password)->{result}{player_id}, $id, 'website ownership persists after restart');
is(game_login('Legacy', $game_password)->{result}{player}{id}, $id, 'game credentials persist after restart');
$worker->close;

done_testing;
