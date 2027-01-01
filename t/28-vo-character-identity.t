use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use Skynet::Database::Worker;

my $dir = tempdir(CLEANUP => 1);
my $path = "$dir/identity.sqlite3";
my $worker = Skynet::Database::Worker->new($path);
my $db = $worker->{dbh};
my $accounts = $worker->{accounts};

sub signup ($web, $game) {
    my $reply = $accounts->register_managed({
        web_username => $web, web_password => 'website password',
        game_username => $game, game_password => 'game password',
    });
    ok($reply->{ok}, "registered $web");
    return $reply->{result}{player_id};
}
my $admin = signup('AdminWeb', 'AdminGame');
my $player = signup('OtherWeb', 'OtherGame');
$db->do('UPDATE player_web_credentials SET is_admin = 1 WHERE player_id = ?', undef, $admin);
sub login ($username, $name, %extra) {
    return $accounts->login({ username => $username, password => 'game password', character_name => $name, %extra });
}
my $legacy = login('AdminGame', 'Original');
my $id = $legacy->{result}{character}{id};
ok($legacy->{ok}, 'legacy login succeeds');
my $other = login('OtherGame', 'Original');
my $other_id = $other->{result}{character}{id};
ok($other->{ok}, 'same name on other account remains independent');
my $alliance = $worker->{alliances}->create({ player_id => $admin, character_id => $id, name => 'OldAlliance' });
ok($alliance->{ok}, 'legacy character has alliance');
my $alliance_id = $alliance->{result}{alliance}{id};
ok($worker->{settings}->set({ player_id => $admin, character_id => $id, name => 'show_target_standing', value => 0 })->{ok},
    'legacy character has saved preference');

# Recreate the v16 schema, retaining the real records and relationships.
$db->do('DROP INDEX characters_legacy_name');
$db->do('ALTER TABLE characters DROP COLUMN retired_at');
$db->do('DROP INDEX characters_vo_id');
$db->do('ALTER TABLE characters DROP COLUMN vo_character_id');
$db->do('DROP TABLE alliance_asteroid_offers');
$db->do('PRAGMA user_version = 16');
$worker->close;
$worker = Skynet::Database::Worker->new($path);
$db = $worker->{dbh};
$accounts = $worker->{accounts};
is($db->selectrow_array('PRAGMA user_version'), 23, 'migrated version 16 to 23');
is_deeply($db->selectall_arrayref('SELECT vo_character_id FROM characters ORDER BY id'), [[undef], [undef]],
    'no identity guessed from names');

sub link_id ($actor, $character, $vo) {
    return $worker->execute({ id => 1, operation => 'private.admin.link_character',
        params => { player_id => $actor, character_id => $character, vo_character_id => $vo } });
}
sub listing () { return $accounts->admin_accounts({ player_id => $admin })->{result} }
is(link_id($player, $id, 12345)->{error}, 'Skynet administrator required', 'regular player denied');
is(link_id($admin, 999, 12345)->{error}, 'Character not found', 'missing character denied');
for my $invalid (undef, '', '0', '-1', '1.1', '1000000000000000', []) {
    is(link_id($admin, $id, $invalid)->{error}, 'Invalid VO character ID', 'invalid ID rejected');
}
ok(link_id($admin, $id, 12345)->{ok}, 'administrator links original record');
ok(link_id($admin, $id, '12345')->{ok}, 'identical link is idempotent');
is(link_id($admin, $other_id, 12345)->{error}, 'VO character ID already linked', 'ID cannot be shared across accounts');
is(link_id($admin, $id, 54321)->{error}, 'Character already linked to a different VO ID', 'cannot replace an assigned ID');
ok(link_id($admin, $other_id, 54321)->{ok}, 'same name may have distinct permanent IDs on different accounts');
is_deeply(listing()->{characters}, [
    { id => $id, player_id => $admin, name => 'Original', vo_character_id => 12345, retired_at => undef },
    { id => $other_id, player_id => $player, name => 'Original', vo_character_id => 54321, retired_at => undef },
], 'admin list shows explicit links without confusing names');
is(scalar @{ listing()->{accounts} }, 2, 'accounts appear once');

is($db->selectrow_array('SELECT alliance_id FROM characters WHERE id = ?', undef, $id), $alliance_id,
    'alliance membership preserved');
is($worker->{settings}->get({ player_id => $admin, character_id => $id })->{result}{character}{show_target_standing}, 0,
    'character preference preserved');
# Reopen a representative v17 database with its old uniqueness constraint.
$db->do('DROP INDEX characters_legacy_name');
$db->do('ALTER TABLE characters DROP COLUMN retired_at');
$db->do('CREATE UNIQUE INDEX characters_v17_name ON characters(player_id, name)');
$db->do('DROP TABLE alliance_asteroid_offers');
$db->do('PRAGMA user_version = 17');
$worker->close;
$worker = Skynet::Database::Worker->new($path);
$db = $worker->{dbh};
$accounts = $worker->{accounts};
is($db->selectrow_array('PRAGMA user_version'), 23, 'v17 upgrades to v23');
is($db->selectrow_array('SELECT vo_character_id FROM characters WHERE id = ?', undef, $id), 12345,
    'v17 link remains after schema rebuild');
is($db->selectrow_array('SELECT admin_character_id FROM alliances WHERE id = ?', undef, $alliance_id), $id,
    'v17 alliance administrator relationship preserved');
is($worker->{settings}->get({ player_id => $admin, character_id => $id })->{result}{character}{show_target_standing}, 0,
    'v17 character preference preserved');
is(login('AdminGame', 'Original')->{error}, 'VO character ID required', 'name-only login cannot select a linked character');
is(login('AdminGame', 'Original', vo_character_id => 12345)->{result}{character}{id}, $id,
    'permanent ID reuses linked Skynet record');
is(login('OtherGame', 'Original', vo_character_id => 54321)->{result}{character}{id}, $other_id, 'other permanent ID selects independent record');
is(login('OtherGame', 'Original', vo_character_id => 12345)->{error},
    'VO character ID belongs to another Skynet account', 'ownership conflict denied');
is(login('AdminGame', 'Renamed', vo_character_id => 12345)->{result}{character}{id}, $id, 'rename preserves ID');
is($db->selectrow_array('SELECT name FROM characters WHERE id = ?', undef, $id), 'Renamed', 'current name saved');
my $reused = login('AdminGame', 'Renamed', vo_character_id => 67890);
ok($reused->{ok}, 'reused name with a new ID can log in');
isnt($reused->{result}{character}{id}, $id, 'reused name receives a new Skynet ID');
is($reused->{result}{character}{alliance_id}, undef, 'new character has no old alliance');
is($worker->{settings}->get({ player_id => $admin, character_id => $reused->{result}{character}{id} })->{result}{character}{show_target_standing}, 1,
    'new character does not inherit saved preference');
my $unlinked = login('OtherGame', 'Legacy');
ok($unlinked->{ok}, 'loopback legacy fixture created');
is(login('OtherGame', 'Legacy', vo_character_id => 67891)->{error},
    'Legacy character needs administrator linking', 'legacy name match does not guess ownership');
ok(link_id($admin, $unlinked->{result}{character}{id}, 67891)->{ok}, 'admin confirms legacy link');
is(login('OtherGame', 'Legacy', vo_character_id => 67891)->{result}{character}{id},
    $unlinked->{result}{character}{id}, 'linked legacy record accessible');


ok(!eval { $db->do('UPDATE characters SET vo_character_id = 12345 WHERE id = ?', undef, $other_id); 1 },
    'database unique index enforces identity');
ok(!eval { $db->do('UPDATE characters SET vo_character_id = -1 WHERE id = ?', undef, $other_id); 1 },
    'database check rejects invalid identity');
is_deeply($db->selectall_arrayref('PRAGMA foreign_key_check'), [], 'all relationships remain valid');

$db->do('UPDATE player_web_credentials SET is_admin = 0 WHERE player_id = ?', undef, $admin);
ok(!link_id($admin, $id, 12345)->{ok}, 'revocation also denies repeated links');
$worker->close;
$worker = Skynet::Database::Worker->new($path);
is($worker->{dbh}->selectrow_array('SELECT vo_character_id FROM characters WHERE id = ?', undef, $id), 12345,
    'link persists after restart');
$worker->close;
done_testing;
