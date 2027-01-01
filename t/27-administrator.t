use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use FindBin;
use DBI;
use Skynet::Database::Worker;

my $dir = tempdir(CLEANUP => 1);
my $path = "$dir/skynet.sqlite3";
my $tool = "$FindBin::Bin/../tools/skynet-admin";

sub admin ($database, @args) {
    open my $out, '-|', $^X, $tool, '--database', $database, @args
        or die "Cannot run administrator tool: $!";
    local $/;
    my $result = <$out> // '';
    close $out;
    return ($?, $result);
}
sub success ($db, @args) {
    my ($status, $result) = admin($db, @args);
    is($status, 0, "operator @args succeeds");
    return $result;
}
sub rejected ($db, @args) {
    my ($status) = admin($db, @args);
    isnt($status, 0, "operator @args rejected");
}

rejected("$dir/missing.sqlite3", 'list');
ok(!-e "$dir/missing.sqlite3", 'operator cannot create a database');
my $foreign = "$dir/foreign.sqlite3";
my $other = DBI->connect("dbi:SQLite:dbname=$foreign", '', '', { RaiseError => 1 });
$other->do('CREATE TABLE stuff (id INTEGER)');
$other->do('PRAGMA user_version = 16');
$other->disconnect;
rejected($foreign, 'grant', 'WebOwner');

my $worker = Skynet::Database::Worker->new($path);
my $accounts = $worker->{accounts};
my $db = $worker->{dbh};
my %signup = (
    web_username => 'WebOwner', web_password => 'website password',
    game_username => 'GameOwner', game_password => 'game password',
);
my $registered = $accounts->register_managed({ %signup, is_admin => 1 });
ok($registered->{ok}, 'website registration succeeds');
my $id = $registered->{result}{player_id};
is($accounts->web_details({ player_id => $id })->{result}{is_admin}, 0,
    'signup cannot grant global administration');
my $basic = $accounts->register({ username => 'GameOnly', password => 'test' });
ok($basic->{ok}, 'game-only development account created');
my $basic_id = $basic->{result}{player}{id};
my $second = $accounts->register_managed({
    web_username => 'OtherWeb', web_password => 'other website',
    game_username => 'OtherGame', game_password => 'other game',
});
ok($second->{ok}, 'second website account created');
my $other_id = $second->{result}{player_id};

# Recreate version 15 and confirm the upgrade preserves the account and
# never promotes any existing user.
$db->do('ALTER TABLE player_web_credentials DROP COLUMN is_admin');
$db->do('DROP INDEX characters_legacy_name');
$db->do('ALTER TABLE characters DROP COLUMN retired_at');
$db->do('DROP INDEX characters_vo_id');
$db->do('ALTER TABLE characters DROP COLUMN vo_character_id');
$db->do('DROP TABLE alliance_asteroid_offers');
$db->do('PRAGMA user_version = 15');
$worker->close;
rejected($path, 'grant', 'WebOwner');
$worker = Skynet::Database::Worker->new($path);
$accounts = $worker->{accounts};
$db = $worker->{dbh};
is($db->selectrow_array('PRAGMA user_version'), 23, 'v15 migrated to v23');
is($accounts->web_details({ player_id => $id })->{result}{is_admin}, 0,
    'existing website account remains an ordinary player');
is($accounts->login_web({ username => 'WebOwner', password => $signup{web_password} })->{result}{player_id},
    $id, 'website password and player identity preserved');
is(success($path, 'list'), "No Skynet administrators.\n", 'no automatic administrator');
is(success($path, 'status', 'webowner'), "WebOwner (player $id): player\n", 'case-insensitive website username');
rejected($path, 'grant', 'GameOwner');
rejected($path, 'grant', 'GameOnly');
rejected($path, 'grant', 'Nobody');

sub listing ($player_id) {
    return $worker->execute({ id => 1, operation => 'private.admin.accounts',
        params => { player_id => $player_id } });
}
is(listing($id)->{error}, 'Skynet administrator required', 'ordinary players denied');
ok(!listing($basic_id)->{ok}, 'game-only player denied');
is(success($path, 'grant', 'WebOwner'), "WebOwner (player $id): administrator\n", 'grant identifies target');
is(success($path, 'grant', 'WebOwner'), "WebOwner (player $id): administrator\n", 'duplicate grant harmless');
is(success($path, 'list'), "WebOwner (player $id): administrator\n", 'list returns administrator');
is($accounts->web_details({ player_id => $id })->{result}{is_admin}, 1, 'live worker sees promotion');

my $listed = listing($id);
ok($listed->{ok}, 'administrator can read account list');
is_deeply($listed->{result}{accounts}, [
    { player_id => $id, game_username => 'GameOwner', web_username => 'WebOwner', is_admin => 1 },
    { player_id => $basic_id, game_username => 'GameOnly', web_username => undef, is_admin => 0 },
    { player_id => $other_id, game_username => 'OtherGame', web_username => 'OtherWeb', is_admin => 0 },
], 'list has only account identity and privilege, including development accounts');
ok(!listing($other_id)->{ok}, 'other account cannot read the list');
my $game = $accounts->login({
    username => 'GameOwner', password => $signup{game_password}, character_name => 'Pilot',
});
ok($game->{ok}, 'administrator game credentials still work');
ok(!exists($game->{result}{player}{is_admin}), 'no global privilege in game login');

$worker->close;
$worker = Skynet::Database::Worker->new($path);
$accounts = $worker->{accounts};
is($accounts->web_details({ player_id => $id })->{result}{is_admin}, 1, 'grant persists after restart');
is(success($path, 'revoke', 'WebOwner'), "WebOwner (player $id): player\n", 'revoke identifies target');
is(success($path, 'revoke', 'WebOwner'), "WebOwner (player $id): player\n", 'duplicate revoke harmless');
is($accounts->web_details({ player_id => $id })->{result}{is_admin}, 0, 'revoke visible without restart');
ok(!listing($id)->{ok}, 'revoked administrator immediately denied');
$worker->close;
done_testing;
