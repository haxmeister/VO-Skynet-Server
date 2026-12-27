use v5.36;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/../../../lib";
use Skynet::Desktop::Intelligence;

my $intel = Skynet::Desktop::Intelligence->new;
ok(!$intel->begin, 'no query without authorization');
$intel->set_access(5, 1, 1);
ok($intel->begin, 'authorized presence request');
ok(!$intel->begin, 'one outstanding query');
ok($intel->finish({ ok => 1, alliance_id => 5, characters => [
    { id => 10, name => 'Pilot', sector => 5597 },
    { id => 11, name => 'Other', sector => undef },
] }), 'snapshot stored');
is($intel->presence_summary, '2 characters online in game', 'count displayed');
is_deeply([$intel->presence_rows], ['Pilot | Odia M-14', 'Other | Sector unknown'], 'location labels and unknown sector');

my $event = { action => 'sighting.reported', alliance_id => 5, name => 'Visitor', sector => 5597,
    observer => { id => 10, name => 'Pilot' } };
ok($intel->record($event), 'same alliance event');
is_deeply([$intel->sighting_rows], ['Visitor | Odia M-14 | Seen by Pilot'], 'literal event row');
ok(!$intel->record({ %$event, alliance_id => 6 }), 'foreign event ignored');
ok(!$intel->record({ %$event, sector => 0 }), 'invalid sector ignored');
$intel->set_access(5, 0, 1);
is_deeply([$intel->presence_rows], [], 'read revocation clears presence');
ok(!$intel->begin, 'cannot request while read revoked');
is_deeply([$intel->sighting_rows], ['Visitor | Odia M-14 | Seen by Pilot'], 'receive grant is separate');
$intel->set_access(5, 1, 0);
is_deeply([$intel->sighting_rows], [], 'receive revocation clears sightings');
ok(!$intel->record($event), 'no event without receive grant');

$intel->set_access(5, 1, 1);
ok($intel->begin, 'query before membership change');
$intel->set_access(6, 1, 1);
ok(!$intel->begin, 'wait for stale reply');
ok($intel->finish({ ok => 1, alliance_id => 5, characters => [{ name => 'Old', sector => 5 }] }),
    'old reply consumes pending request');
is_deeply([$intel->presence_rows], [], 'stale alliance result discarded');
ok($intel->begin, 'new alliance request allowed');
$intel->finish({ ok => 0, error => 'Alliance permission required' });
is($intel->presence_summary, 'Alliance permission required', 'failure displayed without stale presence');
ok($intel->begin, 'refresh after failure');
$intel->finish({ ok => 1, alliance_id => 6, characters => [] });
is($intel->presence_summary, '0 characters online in game', 'empty successful snapshot');
for my $i (1..101) {
    $intel->record({ %$event, alliance_id => 6, name => "Visitor $i" });
}
my @rows = $intel->sighting_rows;
is(scalar @rows, 100, 'history bounded');
like($rows[0], qr/Visitor 101/, 'newest event first');
unlike(join("\n", @rows), qr/Visitor 1 \|/, 'oldest event dropped');
$intel->set_access(undef, 0, 0);
is_deeply([$intel->sighting_rows], [], 'identity change clears private history');
ok(!$intel->record({ %$event, alliance_id => 6 }), 'no old identity event displayed');
$intel->clear;
ok(!$intel->begin, 'disconnect clears access');
done_testing;
