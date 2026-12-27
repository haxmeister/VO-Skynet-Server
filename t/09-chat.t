use v5.36;
use utf8;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/lib";
use Skynet::TestWire qw(frame_message has_frame take_message);
use File::Temp qw(tempdir);
use IO::Socket::INET;
use IO::Select;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use Skynet::Server;
use Skynet::Protocol;

my $directory = tempdir(CLEANUP => 1);
my $path = "$directory/chat.sqlite3";
my $server = Skynet::Server->new(port => 0, database_path => $path);
$server->start;

# Open a real network connection with its own input buffer.
sub peer () {
    my $socket = IO::Socket::INET->new(
        PeerAddr => '127.0.0.1', PeerPort => $server->port, Proto => 'tcp', Timeout => 3
    ) or BAIL_OUT("Could not connect: $!");
    return { socket => $socket, select => IO::Select->new($socket), input => '' };
}

# Send a framed RPC without waiting for a response.
sub send_rpc ($peer, $action, %fields) {
    my $bytes = frame_message({ action => $action, %fields });
    syswrite($peer->{socket}, $bytes) == length($bytes) or BAIL_OUT('Send failed');
}

# Read available bytes without blocking the server event loop.
sub read_peer ($peer) {
    return unless $peer->{select}->can_read(0);
    my $n = sysread($peer->{socket}, my $chunk, 65536);
    BAIL_OUT('Unexpected disconnect') unless $n;
    $peer->{input} .= $chunk;
}

# Read the next complete server frame.
sub receive ($peer) {
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 4;
    while (!has_frame($peer->{input})) {
        BAIL_OUT('Timed out waiting for server message') if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $server->loop->run_once(10);
        read_peer($peer);
    }
    return take_message(\$peer->{input});
}

# Call an RPC that returns a single ordinary response.
sub call ($peer, $action, %fields) {
    send_rpc($peer, $action, %fields);
    my $reply = receive($peer);
    is($reply->{action}, $action . '_result', "$action response");
    return $reply;
}

# Register a test account and log in with its game character.
sub register_game ($username, $name) {
    my $p = peer();
    ok(call($p, 'account.register', username => $username, password => 'x')->{ok}, 'registered');
    ok(call($p, 'account.logout')->{ok}, 'logout before game login');
    my $login = call($p, 'account.login', username => $username, password => 'x', character_name => $name);
    ok($login->{ok}, 'game login');
    return ($p, $login->{character});
}

# Verify a recipient received precisely the expected chat event.
sub got_chat ($peer, $expected, $label) {
    is_deeply(receive($peer), $expected, $label);
}

# Ensure no chat was sent to an excluded connection.
sub no_chat ($peer, $label) {
    $server->loop->run_for(0.025);
    read_peer($peer);
    is($peer->{input}, '', $label);
}

# Construct the expected public or alliance event.
sub message ($channel, $sender, $text, $alliance_id = undef) {
    return { action => 'chat.message', channel => $channel,
        sender => { id => $sender->{id}, name => $sender->{name} }, text => $text,
        (defined($alliance_id) ? (alliance_id => $alliance_id) : ()) };
}

my ($a, $alice) = register_game('Alice', 'Founder');
my ($b, $bob) = register_game('Bobby', 'Member');
my ($c, $carol) = register_game('Carol', 'Other');
my $ito = call($a, 'alliance.create', name => 'ITO')->{alliance};
my $other = call($c, 'alliance.create', name => 'Other')->{alliance};
my $invite = call($a, 'alliance.invite', target_character_id => $bob->{id})->{invitation};
ok(call($b, 'alliance.accept', invitation_id => $invite->{id})->{ok}, 'member joins alliance');

# The same account can have another unaffiliated game character.
my $alt = peer();
my $alt_login = call($alt, 'account.login', username => 'Alice', password => 'x', character_name => 'Alternate');
ok($alt_login->{ok}, 'alternate game character');
my $alternate = $alt_login->{character};
my $desktop = peer();
ok(call($desktop, 'account.login', username => 'Bobby', password => 'x')->{ok}, 'desktop login');
ok(call($desktop, 'account.character_select', character_id => $bob->{id})->{ok}, 'desktop selects same member');
my $account_only = peer();
ok(call($account_only, 'account.login', username => 'Alice', password => 'x')->{ok}, 'account without selected character');
my $anonymous = peer();
ok(!call($anonymous, 'chat.send', channel => 'public', text => 'no')->{ok}, 'anonymous cannot chat');
ok(!call($account_only, 'chat.send', channel => 'public', text => 'no')->{ok}, 'account needs character');

my $text = 'Hello {{literal}} café <&>';
send_rpc($a, 'chat.send', channel => 'public', text => $text,
    sender => { id => $carol->{id}, name => 'Fake' }, alliance_id => $other->{id});
my $event = message('public', $alice, $text);
got_chat($a, $event, 'sender gets public echo with trusted identity');
is_deeply(receive($a), { action => 'chat.send_result', ok => 1 }, 'send acknowledged');
got_chat($b, $event, 'allied member gets public chat');
got_chat($c, $event, 'different alliance gets public chat');
got_chat($alt, $event, 'unallied character gets public chat');
got_chat($desktop, $event, 'same member second connection gets public chat');
no_chat($account_only, 'account-only connection gets no chat');
no_chat($anonymous, 'anonymous connection gets no chat');

send_rpc($desktop, 'chat.send', channel => 'alliance', text => 'Private',
    alliance_id => $other->{id}, sender => { name => 'Fake' });
$event = message('alliance', $bob, 'Private', $ito->{id});
got_chat($desktop, $event, 'desktop alliance echo');
ok(receive($desktop)->{ok}, 'alliance send acknowledged');
got_chat($a, $event, 'administrator gets alliance message');
got_chat($b, $event, 'second connection of same character gets alliance message');
no_chat($c, 'other alliance excluded');
no_chat($alt, 'other character of same player excluded');
no_chat($account_only, 'account-only connection excluded');
no_chat($anonymous, 'anonymous excluded');

ok(!call($alt, 'chat.send', channel => 'alliance', text => 'no', alliance_id => $ito->{id})->{ok}, 'unallied character cannot spoof alliance');
for my $invalid ('', '   ', "one\ntwo", 'x' x 513, ['bad']) {
    ok(!call($a, 'chat.send', channel => 'public', text => $invalid)->{ok}, 'malformed chat rejected');
}
ok(!call($a, 'chat.send', channel => 'unknown', text => 'no')->{ok}, 'unknown channel rejected');
no_chat($b, 'invalid messages not broadcast');

ok(call($b, 'alliance.leave')->{ok}, 'member leaves while second session connected');
send_rpc($a, 'chat.send', channel => 'alliance', text => 'After leave');
$event = message('alliance', $alice, 'After leave', $ito->{id});
got_chat($a, $event, 'remaining administrator receives chat');
ok(receive($a)->{ok}, 'send acknowledged');
no_chat($b, 'departed game character excluded');
no_chat($desktop, 'departed desktop character excluded immediately');
ok(!call($desktop, 'chat.send', channel => 'alliance', text => 'no')->{ok}, 'departed second session cannot send');
$invite = call($a, 'alliance.invite', target_character_id => $bob->{id})->{invitation};
ok(call($b, 'alliance.accept', invitation_id => $invite->{id})->{ok}, 'member rejoins');

my $admin_desktop = peer();
ok(call($admin_desktop, 'account.login', username => 'Alice', password => 'x')->{ok}, 'administrator desktop login');
ok(call($admin_desktop, 'account.character_select', character_id => $alice->{id})->{ok}, 'select administrator');

# Block SQLite writes, start removal, then log out the original administrator.
# The other connections must keep processing chat without waiting for SQLite.
require DBI;
my $lock = DBI->connect("dbi:SQLite:dbname=$path", '', '', { RaiseError => 1 });
$lock->do('BEGIN IMMEDIATE');
send_rpc($a, 'alliance.remove', target_character_id => $bob->{id});
send_rpc($a, 'account.logout');
is_deeply(receive($a), { action => 'account.logout_result', ok => 1 }, 'logout invalidates only the caller reply');
ok($server->database->pending_count, 'membership operation remains outstanding');
send_rpc($admin_desktop, 'chat.send', channel => 'alliance', text => 'During removal');
$event = message('alliance', $alice, 'During removal', $ito->{id});
got_chat($admin_desktop, $event, 'unrelated alliance member chats while SQLite locked');
ok(receive($admin_desktop)->{ok}, 'alliance chat does not wait for worker');
no_chat($b, 'pending removal pauses target delivery');
no_chat($desktop, 'pending removal pauses every target session');
ok(!call($b, 'chat.send', channel => 'alliance', text => 'no')->{ok}, 'pending removal cannot send private chat');

send_rpc($b, 'chat.send', channel => 'public', text => 'Public during removal');
$event = message('public', $bob, 'Public during removal');
got_chat($b, $event, 'public still available during pending membership');
ok(receive($b)->{ok}, 'public acknowledged');
got_chat($desktop, $event, 'second session public');
got_chat($admin_desktop, $event, 'administrator receives public');
got_chat($alt, $event, 'unaffiliated receives public');
got_chat($c, $event, 'foreign alliance receives public');
no_chat($a, 'logged out administrator excluded');
$lock->do('ROLLBACK');
$lock->disconnect;

my $deadline = clock_gettime(CLOCK_MONOTONIC) + 4;
while ($server->database->pending_count) {
    BAIL_OUT('Removal never settled') if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
    $server->loop->run_once(10);
}
is(call($b, 'alliance.status')->{alliance}, undef, 'removal committed even though original requester logged out');
send_rpc($admin_desktop, 'chat.send', channel => 'alliance', text => 'After removal');
got_chat($admin_desktop, message('alliance', $alice, 'After removal', $ito->{id}), 'remaining member receives private');
ok(receive($admin_desktop)->{ok}, 'private acknowledged');
no_chat($b, 'removed member excluded after settlement');
no_chat($desktop, 'removed second session excluded after settlement');
no_chat($a, 'logged out administrator excluded from private');

$invite = call($admin_desktop, 'alliance.invite', target_character_id => $bob->{id})->{invitation};
ok(call($b, 'alliance.accept', invitation_id => $invite->{id})->{ok}, 'member returns');
send_rpc($desktop, 'chat.send', channel => 'alliance', text => 'Back');
$event = message('alliance', $bob, 'Back', $ito->{id});
got_chat($desktop, $event, 'other session can immediately chat after rejoining');
ok(receive($desktop)->{ok}, 'send acknowledged');
got_chat($b, $event, 'game session included');
got_chat($admin_desktop, $event, 'administrator included');
ok(call($desktop, 'account.logout')->{ok}, 'desktop logout');
send_rpc($b, 'chat.send', channel => 'alliance', text => 'Game only');
$event = message('alliance', $bob, 'Game only', $ito->{id});
got_chat($b, $event, 'game remains active');
ok(receive($b)->{ok}, 'send acknowledged');
got_chat($admin_desktop, $event, 'administrator still receives');
no_chat($desktop, 'logged out desktop no longer gets chat');
no_chat($c, 'foreign alliance still excluded');
# Switching a desktop character cannot retain the previous private audience.
ok(call($admin_desktop, 'account.character_select', character_id => $alternate->{id})->{ok}, 'switch administrator desktop to alternate');
send_rpc($b, 'chat.send', channel => 'alliance', text => 'After switch');
got_chat($b, message('alliance', $bob, 'After switch', $ito->{id}), 'remaining member receives private');
ok(receive($b)->{ok}, 'private acknowledged');
no_chat($admin_desktop, 'desktop switching to unallied character excluded');
ok(!call($admin_desktop, 'chat.send', channel => 'alliance', text => 'no')->{ok}, 'switched desktop cannot borrow old membership');
ok(call($admin_desktop, 'account.character_select', character_id => $alice->{id})->{ok}, 'switch desktop back to administrator');
ok(call($b, 'account.logout')->{ok}, 'game logs out');
ok(call($b, 'account.login', username => 'Bobby', password => 'x', character_name => 'Member')->{ok}, 'game reloads existing membership');
send_rpc($b, 'chat.send', channel => 'alliance', text => 'After login');
$event = message('alliance', $bob, 'After login', $ito->{id});
got_chat($b, $event, 'game login restores confirmed membership');
ok(receive($b)->{ok}, 'send acknowledged');
got_chat($admin_desktop, $event, 'reselection restores confirmed membership');

# Broadcast filters fail closed rather than accidentally becoming public.
ok(!eval { $server->broadcast({ action => 'test' }, alliance => undef); 1 }, 'undefined alliance filter rejected');
ok(!eval { $server->broadcast({ action => 'test' }, character_id => undef); 1 }, 'undefined character filter rejected');
ok(!eval { $server->broadcast({ action => 'test' }, permission => 'unknown'); 1 }, 'unsupported permission filter rejected');
no_chat($c, 'invalid filters sent nothing');
$server->stop;
done_testing;
