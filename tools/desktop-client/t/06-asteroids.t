use v5.36;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Skynet::Desktop::Asteroids;
use Skynet::Desktop::View qw(visible_controls);

my $search = Skynet::Desktop::Asteroids->new;
like($search->summary, qr/Enter a sector/, 'initial search instructions');
ok(!defined($search->page('next')), 'no paging before a search');
my $query = { ore => 'Xithricite', minimum => 80 };
ok($search->begin($query), 'new search accepted');
ok(!$search->begin({ sector => 6 }), 'only one pending search');
is($search->summary, 'Searching...', 'pending state shown');
ok(!defined($search->page('next')), 'paging blocked during search');
$query->{ore} = 'Ferric';
ok($search->finish({
    ok => 1, source => 'Flyboy (ITO)', offset => 0, next_offset => 50,
    asteroids => [
        { sector => 5, object_id => 2, ores => { Xithricite => 90, Aquean => 10 } },
        { sector => 6, object_id => 3, ores => {} },
    ],
}), 'reply stored');
is_deeply([$search->rows], [
    'Sector 5 | Object 2 | Xithricite 90%, Aquean 10%',
    'Sector 6 | Object 3 | No recorded ore data',
], 'results render composition and missing data');
like($search->summary, qr/Flyboy \(ITO\).*Xithricite >= 80%.*Showing 1-2/,
    'summary uses original filters, source and page range');
is_deeply($search->page('next'), { ore => 'Xithricite', minimum => 80, offset => 50 },
    'next page reuses original filters');
ok(!defined($search->page('previous')), 'first page has no previous');
ok($search->begin($search->page('next')), 'next page requested');
ok($search->finish({ ok => 1, source => 'Flyboy (ITO)', offset => 50, next_offset => undef,
    asteroids => [{ sector => 5, object_id => 55, ores => { Xithricite => 80 } }] }), 'second page received');
like($search->summary, qr/Showing 51-51/, 'page range updated');
is_deeply($search->page('previous'), { ore => 'Xithricite', minimum => 80, offset => 0 }, 'previous page available');
ok(!defined($search->page('next')), 'last page has no next');
$search->begin({ sector => 999 });
$search->finish({ ok => 0, error => 'Invalid search' });
like($search->summary, qr/Xithricite/, 'failed search does not mislabel previous results');
$search->begin({ sector => 999 });
$search->finish({ ok => 1, source => 'Flyboy (ITO)', offset => 0, asteroids => [] });
like($search->summary, qr/Sector 999.*No matches/, 'empty results labelled clearly');
is_deeply([$search->rows], [], 'empty result has no stale rows');
$search->begin({ sector => 6 });
$search->clear;
ok(!$search->finish({ ok => 1 }), 'disconnected search ignores late reply');
is_deeply([$search->rows], [], 'disconnect clears results');

# Public search controls are available even without a player or character.
my $visible = visible_controls(status => 'Connected', player => undef, character => undef);
ok($visible->{'asteroid-panel'} && !$visible->{'asteroid-offline'}, 'guest can search');
$visible = visible_controls(status => 'Disconnected');
ok(!$visible->{'asteroid-panel'} && $visible->{'asteroid-offline'}, 'offline form hidden');
done_testing;
