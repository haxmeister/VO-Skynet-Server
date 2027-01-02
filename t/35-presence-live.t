use v5.36;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/lib";
use Skynet::TestWire qw(frame_message has_frame take_message);
use File::Temp qw(tempdir);
use IO::Socket::INET;
use IO::Select;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use DBI;
use Crypt::Argon2 qw(argon2id_pass);
use Skynet::Database::Worker;
use Skynet::Server;

my $dir = tempdir(CLEANUP => 1);
my $path = "$dir/presence.sqlite3";
my $worker = Skynet::Database::Worker->new($path);
my $db = $worker->{dbh};
my $hash = argon2id_pass('x', '0123456789abcdef', 2, '19M', 1, 32);
$db->do('INSERT INTO players (id,username,password_hash) VALUES (1,?,?),(2,?,?),(3,?,?)',
    undef, 'Founder', $hash, 'Member', $hash, 'Other', $hash);
$db->do(q{INSERT INTO characters (id,player_id,name) VALUES
    (1,1,'Founder'),(2,2,'Member'),(3,3,'Other'),(4,2,'Desk')});
$db->do(q{INSERT INTO alliances (id,name,admin_character_id) VALUES (1,'One',1),(2,'Two',3)});
$db->do('UPDATE characters SET alliance_id=1 WHERE id IN (1,2,4)');
$db->do('UPDATE characters SET alliance_id=2 WHERE id=3');
$db->do(q{INSERT INTO alliance_permissions (alliance_id,character_id,permission)
    VALUES (1,2,'presence_read'),(1,4,'presence_read')});
$worker->close;

my $server = Skynet::Server->new(port => 0, database_path => $path);
$server->start;
sub peer () {
    my $socket = IO::Socket::INET->new(PeerAddr => '127.0.0.1', PeerPort => $server->port,
        Proto => 'tcp', Timeout => 3) or BAIL_OUT("Connect failed: $!");
    return {socket => $socket, select => IO::Select->new($socket), input => '', events => []};
}
sub read_peer ($peer) {
    return unless $peer->{select}->can_read(0);
    my $n = sysread($peer->{socket}, my $chunk, 65536);
    BAIL_OUT('Unexpected disconnect') unless $n;
    $peer->{input} .= $chunk;
}
sub receive ($peer) {
    my $deadline = clock_gettime(CLOCK_MONOTONIC) + 4;
    until (has_frame($peer->{input})) {
        BAIL_OUT('Timed out waiting for message') if clock_gettime(CLOCK_MONOTONIC) >= $deadline;
        $server->loop->run_once(10);
        read_peer($peer);
    }
    return take_message(\$peer->{input});
}
sub call ($peer, $action, %params) {
    my $bytes = frame_message({action => $action, %params});
    syswrite($peer->{socket}, $bytes) == length($bytes) or BAIL_OUT('Send failed');
    my $reply;
    while (($reply = receive($peer))->{action} =~ /\Apresence\.(?:changed|invalidated)\z/) {
        push @{ $peer->{events} }, $reply;
    }
    is($reply->{action}, $action . '_result', "$action result");
    return $reply;
}
sub login ($user, $name = undef, $peer = peer()) {
    my $reply = call($peer, 'account.login', username => $user, password => 'x',
        (defined($name) ? (character_name => $name) : ()));
    ok($reply->{ok}, "$user logged in");
    is($reply->{presence_live}, 1, 'game login advertises live presence') if defined $name;
    return $peer;
}
sub subscribe ($peer, @ids) {
    my $reply = call($peer, 'presence.subscribe');
    ok($reply->{ok}, 'subscription authorized');
    is_deeply([map { $_->{id} } @{ $reply->{characters} }], \@ids, 'snapshot rows');
    $peer->{revision} = $reply->{revision};
    return $reply;
}
sub delta ($peer, $id, $sector, $removed = 0) {
    my $event = shift(@{ $peer->{events} }) // receive($peer);
    is($event->{action}, 'presence.changed', 'location event');
    is($event->{revision}, ++$peer->{revision}, 'consecutive revision');
    is($event->{character_id}, $id, 'correct character');
    if ($removed) { is($event->{character}, undef, 'offline tombstone') }
    else {
        is($event->{character}{id}, $id, 'row identity');
        is($event->{character}{sector}, $sector, 'effective sector');
    }
    return $event;
}
sub invalidated ($peer, $retry) {
    my $event = shift(@{ $peer->{events} }) // receive($peer);
    is_deeply($event, {action => 'presence.invalidated', retry => $retry}, 'data-free invalidation');
}
sub quiet ($peer, $label) {
    $server->loop->run_for(0.025);
    read_peer($peer);
    is_deeply([$peer->{input}, @{ $peer->{events} }], [''], $label);
}
my $founder = login('Founder', 'Founder');
subscribe($founder, 1);
my $member = login('Member', 'Member');
delta($founder, 2, undef); # online before first sector report
my $other = login('Other', 'Other');
subscribe($other, 3);
quiet($founder, 'other alliance login is private');
ok(call($member, 'presence.update', sector => 5597, sector_faction_id => 3)->{ok}, 'report own location and sector faction');
is(delta($founder, 2, 5597)->{character}{sector_faction_id}, 3, 'delta includes sector faction');
is(subscribe($member, 1, 2)->{characters}[1]{sector_faction_id}, 3, 'snapshot includes sector faction');
ok(!call($member, 'presence.update', sector => 5597, sector_faction_id => 'bad')->{ok},
    'reject invalid faction');
ok(!call($member, 'presence.update', sector => undef, sector_faction_id => 3)->{ok},
    'reject faction for unknown location');
quiet($founder, 'invalid updates do not alter location');

my $second = login('Member', 'Member');
quiet($founder, 'duplicate login does not change effective location');
quiet($member, 'duplicate login emits no event to member');
ok(call($second, 'presence.update', sector => 6)->{ok}, 'second session reports a newer location');
ok(!exists(delta($founder, 2, 6)->{character}{sector_faction_id}), 'legacy update uses unknown faction');
ok(!exists(delta($member, 2, 6)->{character}{sector_faction_id}), 'no stale faction in another session');

close $second->{socket};
is(delta($founder, 2, 5597)->{character}{sector_faction_id}, 3, 'fallback restores location faction');
is(delta($member, 2, 5597)->{character}{sector_faction_id}, 3, 'fallback restores faction for all viewers');
quiet($other, 'other alliance did not see any locations');
my $desk = login('Member');
ok(call($desk, 'account.character_select', character_id => 4)->{ok}, 'desktop selects character');
ok(!call($desk, 'presence.subscribe')->{ok}, 'desktop not a live game subscriber');
is_deeply([map { $_->{id} } @{ call($desk, 'presence.list')->{characters} }], [1,2], 'manual desktop list still works');
ok(call($founder, 'alliance.permission_revoke', target_character_id => 2, permission => 'presence_read')->{ok},
    'revoke live viewer');
invalidated($member, 0);
invalidated($member, 1);
ok(!call($member, 'presence.subscribe')->{ok}, 'revoked viewer cannot reauthorize');
ok(call($member, 'presence.update', sector => 5598)->{ok}, 'revoked viewer can still report');
delta($founder, 2, 5598);
quiet($member, 'revoked viewer receives no location');
ok(call($founder, 'alliance.permission_grant', target_character_id => 2, permission => 'presence_read')->{ok},
    'grant live viewer');
invalidated($member, 0);
invalidated($member, 1);
subscribe($member, 1, 2);
ok(call($member, 'account.logout')->{ok}, 'logout keeps socket open');
delta($founder, 2, undef, 1);
ok(call($founder, 'presence.update', sector => 5)->{ok}, 'founder moves');
delta($founder, 1, 5);
quiet($member, 'old login no longer subscribed');
login('Member', 'Member', $member);
delta($founder, 2, undef);
subscribe($member, 1, 2);
ok(call($founder, 'alliance.remove', target_character_id => 2)->{ok}, 'remove live member');
invalidated($member, 0);
invalidated($member, 1);
delta($founder, 2, undef, 1);
ok(!call($member, 'presence.subscribe')->{ok}, 'removed member cannot subscribe');
ok(call($founder, 'presence.update', sector => 7)->{ok}, 'founder moves again');
delta($founder, 1, 7);
quiet($member, 'removed member receives no location');
quiet($other, 'other alliance receives no location');
quiet($desk, 'desktop receives no unsolicited location');
$server->stop;
done_testing;
