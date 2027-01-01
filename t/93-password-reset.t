use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use Digest::SHA qw(sha256_hex);
use Skynet::Database::Worker;
use Skynet::Database::Account;

my $dir = tempdir(CLEANUP => 1);
my $path = "$dir/reset.sqlite3";
my $worker = Skynet::Database::Worker->new($path);
my $accounts = $worker->{accounts};
my $db = $worker->{dbh};

my $old_password = 'old website password';
my $game_password = 'game-only password';
my $new_password = 'new website password';
my $verified = 'Pilot@Example.org';
my $pending = 'pending@example.org';

my $player = $accounts->register_managed({
    web_username => 'WebPilot', web_password => $old_password,
    game_username => 'GamePilot', game_password => $game_password,
});
ok($player->{ok}, 'account created');
my $id = $player->{result}{player_id};
my $other = $accounts->register_managed({
    web_username => 'OtherWeb', web_password => $old_password,
    game_username => 'OtherGame', game_password => $game_password,
});
ok($other->{ok}, 'another account created');
my $other_id = $other->{result}{player_id};

# Recreate the actual version 13 email table, with a verified address and
# a pending change. Migration must preserve both and all existing credentials.
$db->do('DROP TABLE player_web_email');
Skynet::Database::Account->create_email_schema($db);
my $verify_hash = sha256_hex('old verification');
$db->do(q{
    INSERT INTO player_web_email (player_id, verified_email, pending_email, token_hash, expires_at)
    VALUES (?, ?, ?, ?, ?)
}, undef, $id, $verified, $pending, $verify_hash, time + 3600);
$db->do(q{
    INSERT INTO player_web_email (player_id, pending_email, token_hash, expires_at)
    VALUES (?, ?, ?, ?)
}, undef, $other_id, $verified, sha256_hex('other verification'), time + 3600);
$db->do('ALTER TABLE player_web_credentials DROP COLUMN is_admin');
$db->do('DROP TABLE player_settings');
$db->do('DROP TABLE character_settings');
$db->do('DROP INDEX characters_legacy_name');
$db->do('ALTER TABLE characters DROP COLUMN retired_at');
$db->do('DROP INDEX characters_vo_id');
$db->do('ALTER TABLE characters DROP COLUMN vo_character_id');
$db->do('DROP TABLE alliance_asteroid_offers');
$db->do('PRAGMA user_version = 13');
$worker->close;

$worker = Skynet::Database::Worker->new($path);
$accounts = $worker->{accounts};
$db = $worker->{dbh};
is($db->selectrow_array('PRAGMA user_version'), 23, 'version 13 migrated to 23');
my $details = $accounts->web_details({ player_id => $id })->{result};
is($details->{email}, $verified, 'verified email preserved');
is($details->{pending_email}, $pending, 'pending email preserved');
my ($original_game_hash) = $db->selectrow_array('SELECT password_hash FROM players WHERE id = ?', undef, $id);

sub request_reset ($username, $email, $hash) {
    $accounts->request_password_reset({ username => $username, email => $email, reset_token_hash => $hash });
}
sub redeem_reset ($hash, $password = $new_password) {
    $accounts->reset_password({ reset_token_hash => $hash, web_password => $password });
}
sub new_hash ($name) { sha256_hex($name) }

my $one = new_hash('first');
my $two = new_hash('second');
my $three = new_hash('third');
my $four = new_hash('fourth');
my $five = new_hash('fifth');

is_deeply(request_reset('Unknown', $verified, $one)->{result}, {}, 'unknown username not eligible');
is_deeply(request_reset('WebPilot', $pending, $one)->{result}, {}, 'pending address not eligible');
is_deeply(request_reset('OtherWeb', $verified, $one)->{result}, {}, 'unverified account not eligible');
is_deeply(request_reset('webpilot', lc($verified), $one)->{result}, { email => $verified }, 'case-insensitive match returns stored verified address');
my $stored = $db->selectrow_hashref('SELECT reset_token_hash, reset_expires_at FROM player_web_email WHERE player_id = ?', undef, $id);
is($stored->{reset_token_hash}, $one, 'only token hash stored');
ok($stored->{reset_expires_at} >= time + 1795 && $stored->{reset_expires_at} <= time + 1800, '30-minute expiry');

ok(request_reset('WebPilot', $verified, $two)->{ok}, 'request new link');
ok(!redeem_reset($one)->{ok}, 'older link superseded');
$db->do('UPDATE player_web_email SET reset_expires_at = ? WHERE player_id = ?', undef, time - 1, $id);
ok(!redeem_reset($two)->{ok}, 'expired link refused');
ok(request_reset('WebPilot', $verified, $three)->{ok}, 'request again');
ok($accounts->verify_email({ email_token_hash => $verify_hash })->{ok}, 'pending email verified');
ok(!redeem_reset($three)->{ok}, 'verified email change revokes outstanding reset');
is_deeply(request_reset('WebPilot', $verified, $four)->{result}, {}, 'old email no longer eligible');
is_deeply(request_reset('WebPilot', $pending, $four)->{result}, { email => $pending }, 'new verified email eligible');

# Simulate an unconfirmed replacement requested with the old password.
my $replacement_hash = new_hash('replacement verification');
ok($accounts->request_email({
    player_id => $id, web_password => $old_password,
    email => 'replacement@example.org', email_token_hash => $replacement_hash,
})->{ok}, 'replacement pending');
ok(!redeem_reset($four, 'short')->{ok}, 'short password rejected');
ok(!redeem_reset($four, $game_password)->{ok}, 'game password rejected');
ok(!redeem_reset($four, $old_password)->{ok}, 'current website password rejected');
is($db->selectrow_array('SELECT reset_token_hash FROM player_web_email WHERE player_id = ?', undef, $id), $four, 'failed resets do not consume token');
ok(request_reset('WebPilot', $pending, $five)->{ok}, 'fresh reset link');
$worker->close;
$worker = Skynet::Database::Worker->new($path);
$accounts = $worker->{accounts};
$db = $worker->{dbh};
my $reset = redeem_reset($five);
ok($reset->{ok}, 'valid reset link survives restart and changes password');
is($reset->{result}{player_id}, $id, 'private result identifies sessions to revoke');
ok(!redeem_reset($five)->{ok}, 'link cannot be reused');
ok(!$accounts->verify_email({ email_token_hash => $replacement_hash })->{ok}, 'pending email change cancelled on reset');
my $after = $accounts->web_details({ player_id => $id })->{result};
is($after->{email}, $pending, 'verified address unchanged');
is($after->{pending_email}, undef, 'pending cleared');
ok(!$accounts->login_web({ username => 'WebPilot', password => $old_password })->{ok}, 'old website password rejected');
is($accounts->login_web({ username => 'WebPilot', password => $new_password })->{result}{player_id}, $id, 'new website password works');
is($accounts->login({ username => 'GamePilot', password => $game_password })->{result}{player}{id}, $id, 'game login untouched');
is($db->selectrow_array('SELECT password_hash FROM players WHERE id = ?', undef, $id), $original_game_hash, 'game password hash unchanged');
is($accounts->login_web({ username => 'OtherWeb', password => $old_password })->{result}{player_id}, $other_id, 'other account unaffected');

$worker->close;
done_testing;
