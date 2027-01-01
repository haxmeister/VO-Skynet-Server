use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use Skynet::Database::Worker;

my $dir = tempdir(CLEANUP => 1);
my $path = "$dir/appearance.sqlite3";
my $worker = Skynet::Database::Worker->new($path);
my $database = $worker->{dbh};
my $accounts = $worker->{accounts};
my $alliances = $worker->{alliances};
sub signup ($web, $game) {
    my $reply = $accounts->register_managed({
        web_username => $web, web_password => 'website password',
        game_username => $game, game_password => 'game password',
    });
    ok($reply->{ok}, "registered $game") or BAIL_OUT('Cannot register');
    return $reply->{result}{player_id};
}
sub login ($game, $id, $name, %extra) {
    return $accounts->login({
        username => $game, password => 'game password',
        vo_character_id => $id, character_name => $name, %extra,
    });
}
my $owner = signup('OwnerWeb', 'OwnerGame');
my $other = signup('GuestWeb', 'GuestGame');
$database->do('UPDATE player_web_credentials SET is_admin = 1 WHERE player_id = ?', undef, $owner);
my $leader = login('OwnerGame', 101, 'Leader')->{result}{character}{id};
my $member = login('GuestGame', 202, 'Visitor')->{result}{character}{id};
my %leader = (player_id => $owner, character_id => $leader);
my %member = (player_id => $other, character_id => $member);
ok($alliances->create({%leader, name => 'Alliance One'})->{ok}, 'alliance created');
ok($alliances->invite({%leader, target_character_id => $member})->{ok}, 'invited before migration');

# Recreate v21 from actual records. Only the new columns are absent.
$database->do('ALTER TABLE characters DROP COLUMN faction_id');
$database->do('ALTER TABLE characters DROP COLUMN guild_tag');
$database->do('DROP TABLE alliance_asteroid_offers');
$database->do('PRAGMA user_version = 21');
$worker->close;
$worker = Skynet::Database::Worker->new($path);
$database = $worker->{dbh};
$accounts = $worker->{accounts};
$alliances = $worker->{alliances};
is($database->selectrow_array('PRAGMA user_version'), 23, 'v21 migrated');
my $unknown = $accounts->web_characters({player_id => $owner})->{result}{characters}[0];
is($unknown->{id}, $leader, 'existing character preserved');
ok(!exists $unknown->{faction_id} && !exists $unknown->{guild_tag}, 'nothing guessed for legacy records');
my $first = login('OwnerGame', 101, 'Leader', faction_id => 3, guild_tag => 'ITO')->{result}{character};
is_deeply([@$first{qw(id faction_id guild_tag)}], [$leader, 3, 'ITO'], 'appearance refreshed on authenticated login');
my $second = login('GuestGame', 202, 'Visitor', faction_id => 2, guild_tag => 'FAMY')->{result}{character};
is_deeply([@$second{qw(id faction_id guild_tag)}], [$member, 2, 'FAMY'], 'other character independent');
my $web = $accounts->web_characters({player_id => $other})->{result}{characters}[0];
is_deeply([@$web{qw(faction_id guild_tag)}], [2, 'FAMY'], 'website character appearance');
my $found = $alliances->find_character({%leader, name => 'Visitor'})->{result}{characters}[0];
is_deeply($found, {id => $member, name => 'Visitor', faction_id => 2, guild_tag => 'FAMY'}, 'search includes display fields only');
my $invite = $alliances->invitations(\%member)->{result}{invitations}[0];
is_deeply([@$invite{qw(invited_by invited_by_faction_id invited_by_guild_tag)}],
    ['Leader', 3, 'ITO'], 'invitation gets inviter appearance');
ok($alliances->accept({%member, invitation_id => $invite->{id}})->{ok}, 'invitation preserved and accepted');
my $roster = $alliances->status(\%leader)->{result}{members};
my ($visitor) = grep { $_->{id} == $member } @$roster;
is_deeply([@$visitor{qw(faction_id guild_tag)}], [2, 'FAMY'], 'roster includes appearance');
my ($admin_row) = grep { $_->{id} == $member } @{$accounts->admin_accounts({player_id => $owner})->{result}{characters}};
is_deeply([@$admin_row{qw(faction_id guild_tag)}], [2, 'FAMY'], 'admin list includes appearance');

ok(!login('OwnerGame', 202, 'Visitor', faction_id => 1, guild_tag => 'BAD')->{ok}, 'another account cannot change record');
ok(!$accounts->login({username => 'GuestGame', password => 'wrong', character_name => 'Visitor',
    vo_character_id => 202, faction_id => 1, guild_tag => 'BAD'})->{ok}, 'bad password cannot change appearance');
my $old = login('GuestGame', 202, 'Visitor')->{result}{character};
is_deeply([@$old{qw(faction_id guild_tag)}], [2, 'FAMY'], 'old client does not clear metadata');
my $bad = login('GuestGame', 202, 'Visitor', faction_id => 99, guild_tag => "BAD\x7f")->{result}{character};
is_deeply([@$bad{qw(faction_id guild_tag)}], [2, 'FAMY'], 'invalid cosmetic data ignored');
my $changed = login('GuestGame', 202, 'Visitor', faction_id => 2, guild_tag => '')->{result}{character};
is($changed->{guild_tag}, '', 'explicit no-guild clears tag');
is_deeply($database->selectall_arrayref('PRAGMA foreign_key_check'), [], 'relationships intact');
$worker->close;
$worker = Skynet::Database::Worker->new($path);
$accounts = $worker->{accounts};
my $after = $accounts->character_list({player_id => $other})->{result}{characters}[0];
is_deeply([@$after{qw(id faction_id guild_tag)}], [$member, 2, ''], 'appearance persists across worker restart');
$worker->close;
done_testing;
