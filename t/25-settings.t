use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use IO::Socket::INET;
use IO::Select;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use FindBin;
use lib "$FindBin::Bin/lib";
use Skynet::TestWire qw(frame_message has_frame take_message);
use Skynet::Server;
use JSON::PP ();

my $dir = tempdir(CLEANUP => 1);
my $path = "$dir/settings.sqlite3";
my $server = Skynet::Server->new(port => 0, database_path => $path);
$server->start;
my $web = $server->web_accounts;
my $account_defaults = { show_public_chat => 1, show_alliance_chat => 1 };
my $character_defaults = { show_target_standing => 1 };

sub wait_until ($condition) {
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 5;
    while (!$condition->()) {
        return 0 if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $server->loop->run_once(10);
    }
    return 1;
}

sub web_call ($method, @args) {
    my $reply;
    $web->$method(@args, sub ($r) { $reply = $r });
    wait_until(sub { $reply }) or BAIL_OUT("No website response to $method");
    return $reply;
}

sub register ($suffix) {
    my $reply = web_call('register', {
        web_username => "Web$suffix", web_password => 'WebsitePass123',
        game_username => "Game$suffix", game_password => 'GamePassword123',
    });
    ok($reply->{ok}, 'registered website account');
    return $reply->{result}{player_id};
}

sub web_login ($suffix) {
    my $reply = web_call('login', { username => "Web$suffix", password => 'WebsitePass123' });
    ok($reply->{ok}, 'website login succeeds');
    return $reply->{session_token};
}
sub peer () {
    my $socket = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $server->port,
        Proto => 'tcp', Timeout => 3) or BAIL_OUT("Connect failed: $!");
    return { socket => $socket, select => IO::Select->new($socket), input => '' };
}
sub send_messages ($peer, @messages) {
    my $bytes = join '', map { frame_message($_) } @messages;
    my $written = syswrite($peer->{socket}, $bytes);
    BAIL_OUT('Incomplete game request') unless defined($written) && $written == length($bytes);
}
sub receive ($peer) {
    wait_until(sub {
        if ($peer->{select}->can_read(0)) {
            my $n = sysread($peer->{socket}, my $bytes, 4096);
            BAIL_OUT('Unexpected disconnect') unless $n;
            $peer->{input} .= $bytes;
        }
        return has_frame($peer->{input});
    }) or BAIL_OUT('No game response');
    return take_message(\$peer->{input});
}
sub game_login ($peer, $suffix, $name) {
    send_messages($peer, { action => 'account.login', username => "Game$suffix",
        password => 'GamePassword123', character_name => $name });
    my $reply = receive($peer);
    ok($reply->{ok}, "game login as $name");
    return $reply->{character}{id};
}
sub read_settings ($peer) {
    send_messages($peer, { action => 'settings.get' });
    return receive($peer);
}
# A ping following a write must not have an earlier unrelated notification.
sub only_pong ($peer, $label) {
    send_messages($peer, { action => 'system.ping' });
    is_deeply(receive($peer), { action => 'system.pong' }, $label);
}

my $owner_id = register('Owner');
my $other_id = register('Other');
my $owner = web_login('Owner');
my $other = web_login('Other');
is_deeply(web_call('settings_get', $owner, {}), { ok => 1, result => {
    account => $account_defaults, character_id => undef, character => undef
} }, 'account defaults available before any character exists');

my ($miner, $trader, $foreign) = (peer(), peer(), peer());
is(read_settings($miner)->{error}, 'Login required', 'settings require game login');
my $miner_id = game_login($miner, 'Owner', 'Miner');
my $trader_id = game_login($trader, 'Owner', 'Trader');
my $foreign_id = game_login($foreign, 'Other', 'Miner');
is_deeply(read_settings($miner), {
    action => 'settings.get_result', ok => 1, account => $account_defaults,
    character_id => $miner_id, character => $character_defaults,
}, 'game receives account and selected character defaults');
send_messages($miner, { action => 'settings.get', character_id => $foreign_id });
is(receive($miner)->{error}, 'Unexpected settings field', 'game cannot choose a foreign character');
send_messages($miner,
    { action => 'settings.set', name => 'show_public_chat', value => 0 },
    { action => 'private.settings.set', name => 'show_public_chat', value => 0 });
only_pong($miner, 'game cannot dispatch settings writes');
is_deeply(read_settings($miner)->{account}, $account_defaults, 'game writes had no effect');

is(web_call('settings_get', $owner, { character_id => $foreign_id })->{error},
    'Character not found on this account', 'foreign read denied');
is(web_call('settings_set', $owner, { character_id => $foreign_id, name => 'show_target_standing', value => 0 })->{error},
    'Character not found on this account', 'foreign write denied');
only_pong($foreign, 'denied write does not notify foreign character');

ok(web_call('settings_set', $owner, { name => 'show_public_chat', value => JSON::PP::false })->{ok},
    'account preference saved');
for my $peer ($miner, $trader) {
    is_deeply(receive($peer), { action => 'settings.invalidated', scope => 'account' },
        'account change notifies each connected character');
    is_deeply(read_settings($peer)->{account}, { show_public_chat => 0, show_alliance_chat => 1 },
        'account change visible without overwriting other setting');
}
only_pong($foreign, 'account change not delivered to a different account');
is_deeply(read_settings($foreign)->{account}, $account_defaults, 'other account unchanged');

ok(web_call('settings_set', $owner, { character_id => $miner_id, name => 'show_target_standing', value => 0 })->{ok},
    'character preference saved');
is_deeply(receive($miner), { action => 'settings.invalidated', scope => 'character' },
    'character change delivered to selected character');
only_pong($trader, 'character change not delivered to sibling character');
only_pong($foreign, 'character change not delivered to foreign character');
is_deeply(read_settings($miner)->{character}, { show_target_standing => 0 }, 'changed character reads own value');
is_deeply(read_settings($trader)->{character}, $character_defaults, 'other owned character retains defaults');
is_deeply(web_call('settings_get', $owner, { character_id => $miner_id })->{result}, {
    character_id => $miner_id, account => { show_public_chat => 0, show_alliance_chat => 1 },
    character => { show_target_standing => 0 }
}, 'website and game agree');
is(web_call('settings_set', $owner, { name => 'server_host', value => 1 })->{error},
    'Unknown setting for this scope', 'connection settings not remotely writable');
is(web_call('settings_set', $owner, { name => 'show_alliance_chat', value => 2 })->{error},
    'Setting value must be 0 or 1', 'invalid value rejected');

close $_->{socket} for ($miner, $trader, $foreign);
$server->stop;
$server = Skynet::Server->new(port => 0, database_path => $path);
$server->start;
$web = $server->web_accounts;
$owner = web_login('Owner');
is_deeply(web_call('settings_get', $owner, { character_id => $miner_id })->{result}, {
    character_id => $miner_id, account => { show_public_chat => 0, show_alliance_chat => 1 },
    character => { show_target_standing => 0 },
}, 'both scopes persist across server restart');

# Exercise a real version 14 to 15 upgrade on the same disposable database.
# Remove later settings tables, administrator privilege and VO identity to restore v14.
$server->stop;
require DBI;
my $db = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1 });
$db->do('ALTER TABLE player_web_credentials DROP COLUMN is_admin');
$db->do('DROP TABLE player_settings');
$db->do('DROP TABLE character_settings');
$db->do('DROP INDEX characters_legacy_name');
$db->do('ALTER TABLE characters DROP COLUMN retired_at');
$db->do('DROP INDEX characters_vo_id');
$db->do('ALTER TABLE characters DROP COLUMN vo_character_id');
$db->do('DROP TABLE alliance_asteroid_offers');
$db->do('PRAGMA user_version = 14');
$db->disconnect;
$server = Skynet::Server->new(port => 0, database_path => $path);
$server->start;
$web = $server->web_accounts;
$owner = web_login('Owner');
is_deeply(web_call('settings_get', $owner, { character_id => $miner_id })->{result}, {
    character_id => $miner_id, account => $account_defaults, character => $character_defaults,
}, 'v14 migration preserves account and character and supplies defaults');
$db = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1 });
is($db->selectrow_array('PRAGMA user_version'), 23, 'v14 marked as migrated');
$db->disconnect;
$server->stop;
done_testing;
