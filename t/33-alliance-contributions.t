use v5.36;
use Test::More;
use File::Temp qw(tempdir);
use Skynet::Database::Worker;

my $dir = tempdir(CLEANUP => 1);
my $path = "$dir/contributions.sqlite3";
my $worker = Skynet::Database::Worker->new($path);
my $db = $worker->{dbh};

$db->do(q{INSERT INTO players (id, username, password_hash) VALUES
    (1, 'Source', 'unused'), (2, 'Destination', 'unused'), (3, 'Other', 'unused')});
$db->do(q{INSERT INTO characters (id, player_id, name) VALUES
    (1, 1, 'Source Lead'), (2, 2, 'Destination Lead'), (3, 3, 'Member'),
    (4, 3, 'Other Lead'), (5, 1, 'Alternate')});
$db->do(q{INSERT INTO alliances (id, name, admin_character_id) VALUES
    (1, 'Source', 1), (2, 'Destination', 2), (3, 'Other', 4)});
$db->do('UPDATE characters SET alliance_id = 1 WHERE id = 1');
$db->do('UPDATE characters SET alliance_id = 2 WHERE id IN (2,3)');
$db->do('UPDATE characters SET alliance_id = 3 WHERE id = 4');
$db->do(q{INSERT INTO asteroids (id, sector, object_id, alliance_id) VALUES
    (1, 42, 1, 1), (2, 42, 2, 1), (3, 42, 3, 1), (4, 42, 2, 2),
    (5, 42, 3, NULL), (6, 42, 1, 3)});
$db->do(q{INSERT INTO asteroid_ores VALUES
    (1, 'Ferric', 75), (1, 'Aquean', 25), (2, 'Ferric', 90),
    (3, 'Ferric', 80), (4, 'Aquean', 100), (5, 'Aquean', 100), (6, 'Aquean', 100)});
$db->do('DROP TABLE alliance_asteroid_offers');
$db->do('PRAGMA user_version = 22');
$worker->close;
$worker = Skynet::Database::Worker->new($path);
$db = $worker->{dbh};
is($db->selectrow_array('PRAGMA user_version'), 23, 'v22 upgrades without losing scans');
is($db->selectrow_array('SELECT count(*) FROM asteroids'), 6, 'existing asteroid rows preserved');

my %source = (player_id => 1, character_id => 1, alliance_id => 1);
my %dest = (player_id => 2, character_id => 2, alliance_id => 2);
my %member = (player_id => 3, character_id => 3, alliance_id => 2);
my %other = (player_id => 3, character_id => 4, alliance_id => 3);
my $req = 0;
sub call ($action, $actor, %extra) {
    return $worker->execute({ id => ++$req, operation => "private.alliance.$action", params => { %$actor, %extra } });
}
sub offer_id ($actor) {
    my $offers = call('contribution_list', $actor)->{result}{offers};
    return $offers->[0]{id};
}
sub count ($alliance) {
    return $db->selectrow_array('SELECT count(*) FROM asteroids WHERE alliance_id IS ?', undef, $alliance);
}
sub ores ($alliance, $object) {
    return $db->selectall_arrayref(q{
        SELECT o.ore, o.percentage FROM asteroid_ores o JOIN asteroids a ON a.id = o.asteroid_id
        WHERE a.alliance_id IS ? AND a.sector = 42 AND a.object_id = ? ORDER BY o.ore
    }, undef, $alliance, $object);
}

is(call('contribution_offer', \%member, name => 'Source')->{error}, 'Alliance administrator required', 'ordinary member cannot offer');
is(call('contribute_public', { %source, player_id => 2 })->{error}, 'Alliance administrator required', 'forged ownership denied');
is(call('contribute_public', { %source, alliance_id => 2 })->{error}, 'Alliance membership changed; refresh', 'stale alliance denied');
is(call('contribution_offer', \%source, name => 'source')->{error}, 'Cannot contribute to your own alliance', 'self offer denied');
is(call('contribution_offer', \%source, name => 'missing')->{error}, 'Target alliance not found', 'unknown destination denied');
ok(call('contribution_offer', \%source, name => 'destination')->{ok}, 'offer sent by source administrator');
my $offer = offer_id(\%source);
is(offer_id(\%dest), $offer, 'recipient sees pending offer');
is(scalar @{call('contribution_list', \%other)->{result}{offers}}, 0, 'other alliance sees no offer');
ok(!call('contribution_list', \%member)->{ok}, 'ordinary member cannot list offers');
is(count(2), 1, 'offer alone copies nothing');
ok(!call('contribution_offer', \%source, name => 'Destination')->{ok}, 'duplicate pending offer denied');
ok(!call('contribution_accept', \%source, offer_id => $offer)->{ok}, 'sender cannot accept');
ok(!call('contribution_accept', \%other, offer_id => $offer)->{ok}, 'unrelated administrator cannot accept');
ok(!call('contribution_accept', \%member, offer_id => $offer)->{ok}, 'recipient member cannot accept');
ok(!call('contribution_cancel', \%dest, offer_id => $offer)->{ok}, 'recipient cannot cancel sender offer');
is(call('disband', \%source, disposition => 'discard')->{error},
    'Resolve pending contribution offers before disbanding', 'source cannot disband with pending offer');
is(call('disband', \%dest, disposition => 'public')->{error},
    'Transfer administration before disbanding', 'multi-member alliance cannot disband');

# Restart to verify the recipient can still accept the same offer.
$worker->close;
$worker = Skynet::Database::Worker->new($path);
$db = $worker->{dbh};
my $result = call('contribution_accept', \%dest, offer_id => $offer);
ok($result->{ok}, 'recipient administrator accepts after restart');
is($result->{result}{copied}, 1, 'only missing, nonpublic asteroid copied');
is_deeply(ores(2, 1), [['Aquean', 25], ['Ferric', 75]], 'entire ore map copied');
is_deeply(ores(2, 2), [['Aquean', 100]], 'existing destination scan unchanged');
is_deeply(ores(undef, 3), [['Aquean', 100]], 'public duplicate unchanged');
is_deeply(ores(3, 1), [['Aquean', 100]], 'unrelated alliance unchanged');
is(count(1), 3, 'source scans remain');
is(call('contribution_list', \%source)->{result}{offers}[0]{state}, 'accepted', 'sender sees acceptance');
ok(!call('contribution_accept', \%dest, offer_id => $offer)->{ok}, 'offer cannot be accepted twice');

ok(call('contribution_offer', \%source, name => 'Destination')->{ok}, 'can offer again later');
my $second = offer_id(\%source);
isnt($second, $offer, 'replacement offer has fresh ID');
ok(!call('contribution_accept', \%dest, offer_id => $offer)->{ok}, 'stale accept denied');
ok(call('contribution_decline', \%dest, offer_id => $second)->{ok}, 'recipient can decline');
ok(call('contribution_offer', \%source, name => 'Destination')->{ok}, 'can offer after decline');
ok(call('contribution_cancel', \%source, offer_id => offer_id(\%source))->{ok}, 'sender can cancel');

# Public contribution preserves all source rows and public duplicates.
my $pub = call('contribute_public', \%source);
is($pub->{result}{copied}, 2, 'two missing scans contributed to public');
is(count(1), 3, 'public contribution does not move records');
is(call('contribute_public', \%source)->{result}{copied}, 0, 'public contribution is idempotent');
is_deeply(ores(undef, 1), [['Aquean', 25], ['Ferric', 75]], 'public map complete');

# Create an additional private scan, outstanding invitation, grant and standing.
$db->do('INSERT INTO asteroids (sector, object_id, alliance_id) VALUES (42, 4, 1)');
my $new = $db->sqlite_last_insert_rowid;
$db->do('INSERT INTO asteroid_ores VALUES (?, ?, ?)', undef, $new, 'Ferric', 100);
$db->do('INSERT INTO alliance_invitations (alliance_id, character_id, invited_by) VALUES (1, 5, 1)');
$db->do(q{INSERT INTO alliance_permissions VALUES (1, 1, 'invite')});
$db->do(q{INSERT INTO alliance_standings (alliance_id, vo_character_id, name, standing, warranty_expires_at)
    VALUES (1, 999, 'Test', 'ally', 9999999999)});
$db->do(q{CREATE TRIGGER fail_disband BEFORE DELETE ON alliances WHEN OLD.id = 1 BEGIN
    SELECT RAISE(ABORT, 'test failure'); END});
ok(!call('disband', \%source, disposition => 'public')->{ok}, 'failed delete rolls back entire disband');
is(count(1), 4, 'failed disband retains all private scans');
is_deeply(ores(undef, 4), [], 'failed disband rolls back public copy');
is($db->selectrow_array('SELECT alliance_id FROM characters WHERE id = 1'), 1, 'membership retained on failure');
$db->do('DROP TRIGGER fail_disband');

$result = call('disband', \%source, disposition => 'public');
ok($result->{ok}, 'sole administrator can publish and disband');
is($result->{result}{copied}, 1, 'last scan published during disband');
is(count(1), 0, 'private scans removed');
is(count(undef), 4, 'all public scans retained');
is_deeply(ores(2, 1), [['Aquean', 25], ['Ferric', 75]], 'previous private contribution remains');
is($db->selectrow_array('SELECT alliance_id FROM characters WHERE id = 1'), undef, 'administrator unaffiliated');
for my $table (qw(alliance_invitations alliance_permissions alliance_standings)) {
    is($db->selectrow_array("SELECT count(*) FROM $table WHERE alliance_id = 1"), 0, "$table cleaned");
}
is($db->selectrow_array('SELECT count(*) FROM alliance_asteroid_offers WHERE source_id = 1 OR target_id = 1'), 0, 'offers cleaned');
my $recreated = $worker->{alliances}->create({ %source, name => 'Source' });
ok($recreated->{ok}, 'name can be used again');
$source{alliance_id} = $recreated->{result}{alliance}{id};
ok(call('contribution_offer', \%source, name => 'Other')->{ok}, 'new source can offer data');
is(call('disband', \%other, disposition => 'discard')->{error},
    'Resolve pending contribution offers before disbanding', 'recipient cannot disband with incoming pending offer');
my $new_offer = offer_id(\%source);
my $invite = $worker->{alliances}->invite({ %source, target_character_id => 5 })->{result}{invitation}{id};
ok($worker->{alliances}->accept({ player_id => 1, character_id => 5, invitation_id => $invite })->{ok},
    'another member joins');
ok($worker->{alliances}->transfer({ %source, target_character_id => 5 })->{ok}, 'source transfers administration');
is(call('contribution_list', \%other)->{result}{offers}[0]{state}, 'cancelled', 'transfer cancels outgoing offer');
ok(!call('contribution_accept', \%other, offer_id => $new_offer)->{ok}, 'cannot accept cancelled offer after transfer');
ok(call('disband', \%other, disposition => 'discard')->{ok}, 'sole administrator can discard and disband');
is(count(3), 0, 'discard removes only chosen private collection');
is(count(undef), 4, 'discard leaves public collection intact');
is_deeply($db->selectall_arrayref('PRAGMA foreign_key_check'), [], 'all foreign keys remain valid');
$worker->close;
done_testing;
