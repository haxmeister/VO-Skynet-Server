use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use Digest::SHA qw(sha256_hex);
use Skynet::Database::Worker;
use Skynet::Database::Account;

my $dir = tempdir(CLEANUP => 1);
my $path = "$dir/accounts.sqlite3";
my $worker = Skynet::Database::Worker->new($path);
my $accounts = $worker->{accounts};

my %credentials = (
    web_username => 'OldWeb', web_password => 'website pass',
    game_username => 'OldGame', game_password => 'game passphrase',
);
my $old = $accounts->register_managed(\%credentials);
ok($old->{ok}, 'legacy website account created');
my $id = $old->{result}{player_id};
my $db = $worker->{dbh};
$db->do('DROP TABLE player_web_email');
$db->do('ALTER TABLE player_web_credentials DROP COLUMN is_admin');
$db->do('DROP TABLE player_settings');
$db->do('DROP TABLE character_settings');
$db->do('DROP INDEX characters_legacy_name');
$db->do('ALTER TABLE characters DROP COLUMN retired_at');
$db->do('DROP INDEX characters_vo_id');
$db->do('ALTER TABLE characters DROP COLUMN vo_character_id');
$db->do('DROP TABLE alliance_asteroid_offers');
$db->do('PRAGMA user_version = 12');
$worker->close;
$worker = Skynet::Database::Worker->new($path);
$accounts = $worker->{accounts};
$db = $worker->{dbh};
is($db->selectrow_array('PRAGMA user_version'), 23, 'version 12 upgraded');
is($accounts->login_web({ username => 'OldWeb', password => $credentials{web_password} })->{result}{player_id}, $id, 'website account preserved');
is($accounts->login({ username => 'OldGame', password => $credentials{game_password} })->{result}{player}{id}, $id, 'game account preserved');

sub details () { $accounts->web_details({ player_id => $id })->{result} }
sub request_email ($email, $hash, $password = $credentials{web_password}) {
    return $accounts->request_email({ player_id => $id, email => $email,
        email_token_hash => $hash, web_password => $password });
}
sub redeem ($hash) { $accounts->verify_email({ email_token_hash => $hash }) }

is(details()->{email}, undef, 'legacy account has no verified email');
is(details()->{pending_email}, undef, 'legacy account has no pending email');
my ($one, $two, $three) = map { sha256_hex($_ x 64) } qw(a b c);
ok(!request_email('invalid', $one)->{ok}, 'worker rejects invalid mailbox');
ok(!request_email('old@example.org', $one, 'wrong')->{ok}, 'worker requires website password');
ok(request_email('old@example.org', $one)->{ok}, 'legacy account stages address');
my $row = $db->selectrow_hashref('SELECT * FROM player_web_email WHERE player_id = ?', undef, $id);
is($row->{token_hash}, $one, 'hash stored');
ok($row->{expires_at} >= time + 86_395 && $row->{expires_at} <= time + 86_400, '24 hour expiry');
is(details()->{pending_email}, 'old@example.org', 'pending address recorded');
ok(!defined(details()->{email}), 'pending is not verified');
ok(redeem($one)->{ok}, 'first address verified');
is(details()->{email}, 'old@example.org', 'verified address saved');
ok(!defined(details()->{pending_email}), 'pending cleared');
ok(!redeem($one)->{ok}, 'used token rejected');
ok(request_email('new@example.org', $two)->{ok}, 'new address staged');
ok(request_email('new@example.org', $three)->{ok}, 'resend rotates token');
is(details()->{email}, 'old@example.org', 'old address remains verified');
ok(!redeem($two)->{ok}, 'old token rejected after resend');

$worker->close;
$worker = Skynet::Database::Worker->new($path);
$accounts = $worker->{accounts};
$db = $worker->{dbh};
ok(redeem($three)->{ok}, 'verification token survives restart');
is(details()->{email}, 'new@example.org', 'verified address replaced only on confirmation');
ok(!defined(details()->{pending_email}), 'replacement clears pending address');
ok(!redeem($three)->{ok}, 'replacement token single use');
is($accounts->login({ username => 'OldGame', password => $credentials{game_password} })->{result}{player}{id}, $id, 'game credentials unchanged');

$worker->close;
done_testing;
