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
sub login ($username, $name) {
    return $accounts->login({ username => $username, password => 'game password', character_name => $name });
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
$db->do('DROP INDEX characters_vo_id');
$db->do('ALTER TABLE characters DROP COLUMN vo_character_id');
$db->do('PRAGMA user_version = 16');
$worker->close;
$worker = Skynet::Database::Worker->new($path);
$db = $worker->{dbh};
$accounts = $worker->{accounts};
is($db->selectrow_array('PRAGMA user_version'), 17, 'migrated version 16 to 17');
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
    { id => $id, player_id => $admin, name => 'Original', vo_character_id => 12345 },
    { id => $other_id, player_id => $player, name => 'Original', vo_character_id => 54321 },
], 'admin list shows explicit links without confusing names');
is(scalar @{ listing()->{accounts} }, 2, 'accounts appear once');

is($db->selectrow_array('SELECT alliance_id FROM characters WHERE id = ?', undef, $id), $alliance_id,
    'alliance membership preserved');
is($worker->{settings}->get({ player_id => $admin, character_id => $id })->{result}{character}{show_target_standing}, 0,
    'character preference preserved');
is(login('AdminGame', 'Original')->{result}{character}{id}, $id,
    'legacy plugin login continues using same Skynet record during transition');
is(login('OtherGame', 'Original')->{result}{character}{id}, $other_id, 'other legacy login unchanged');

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
