use v5.36;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/../../../lib";
use Skynet::Desktop::Asteroids;
use Skynet::Desktop::View qw(visible_controls);

my $search = Skynet::Desktop::Asteroids->new;
like($search->summary, qr/Enter a system or sector/, 'initial search instructions');
ok(!defined($search->page('next')), 'no paging before a search');
my $query = { ore => 'Xithricite', minimum => 80 };
ok($search->begin($query), 'new search accepted');
ok(!$search->begin({ sector => 6 }), 'only one pending search');
is($search->summary, 'Searching...', 'pending state shown');
ok(!defined($search->page('next')), 'paging blocked during search');
$query->{ore} = 'Ferric';
ok($search->finish({
    ok => 1, scope => 'public', offset => 0, next_offset => 50,
    asteroids => [
        { sector => 5, object_id => 2, ores => { Xithricite => 90, Aquean => 10 } },
        { sector => 6, object_id => 3, ores => {} },
    ],
}), 'reply stored');
is_deeply([$search->rows], [
    'Sol II E-1 | Object 2 | Xithricite 90%, Aquean 10%',
    'Sol II F-1 | Object 3 | No recorded ore data',
], 'results render composition and missing data');
like($search->summary, qr/Public data.*Xithricite >= 80%.*Showing 1-2/,
    'summary uses original filters, public scope and page range');
is_deeply($search->page('next'), { ore => 'Xithricite', minimum => 80, offset => 50 },
    'next page reuses original filters');
ok(!defined($search->page('previous')), 'first page has no previous');
ok($search->begin($search->page('next')), 'next page requested');
ok($search->finish({ ok => 1, scope => 'public', offset => 50, next_offset => undef,
    asteroids => [{ sector => 5, object_id => 55, ores => { Xithricite => 80 } }] }), 'second page received');
like($search->summary, qr/Showing 51-51/, 'page range updated');
is_deeply($search->page('previous'), { ore => 'Xithricite', minimum => 80, offset => 0 }, 'previous page available');
ok(!defined($search->page('next')), 'last page has no next');
$search->begin({ sector => 999 });
$search->finish({ ok => 0, error => 'Invalid search' });
like($search->summary, qr/Xithricite/, 'failed search does not mislabel previous results');
$search->begin({ sector => 999 });
$search->finish({ ok => 1, scope => 'public', offset => 0, asteroids => [] });
like($search->summary, qr/Deneb G-15.*No matches/, 'empty results labelled clearly');
is_deeply([$search->rows], [], 'empty result has no stale rows');
$search->begin({ sector => 'Odia M-14' });
$search->finish({ ok => 1, scope => 'public', offset => 0, asteroids => [
    { sector => 5597, object_id => 11, ores => {} },
    { sector => 8232, object_id => 12, ores => {} },
    { sector => 9999, object_id => 13, ores => {} },
] });
is_deeply([$search->rows], [
    'Odia M-14 | Object 11 | No recorded ore data',
    'Unknown H-3 | Object 12 | No recorded ore data',
    'Sector 9999 | Object 13 | No recorded ore data',
], 'known, Unknown and unmapped sector displays');
like($search->summary, qr/Odia M-14/, 'named sector displayed in search summary');
$search->begin({ system => 'odia', ore => 'Ferric', minimum => 80 });
$search->finish({ ok => 1, scope => 'public', offset => 0, next_offset => 50, asteroids => [
    { sector => 5597, object_id => 1, ores => { Ferric => 98 } },
] });
like($search->summary, qr/Odia \(all sectors\).*Ferric >= 80%/, 'whole system summary shows scope and filters');
is_deeply($search->page('next'), { system => 'odia', ore => 'Ferric', minimum => 80, offset => 50 },
    'paging preserves system filter');
$search->begin({ ore => 'Ferric', minimum => 80, group_by => 'system' });
$search->finish({ ok => 1, scope => 'public', group_by => 'system', offset => 0, next_offset => 50, groups => [
    { system_id => 22, name => 'Odia', count => 422, best_percentage => 100 },
    { system_id => 19, name => 'Dau', count => 1, best_percentage => 85 },
] });
is_deeply([$search->rows], [
    'Odia | 422 matching asteroids | Best Ferric 100%',
    'Dau | 1 matching asteroid | Best Ferric 85%',
], 'system summary shows counts and best ore');
like($search->summary, qr/Showing 1-2 systems/, 'summary counts distinct systems');
is_deeply($search->page('next'), { ore => 'Ferric', minimum => 80, group_by => 'system', offset => 50 },
    'group paging retains grouping and filters');
$search->begin({ system => 'Odia', group_by => 'sector' });
$search->finish({ ok => 1, scope => 'public', group_by => 'sector', offset => 0, groups => [
    { sector => 5597, name => 'Odia M-14', count => 55 },
] });
is_deeply([$search->rows], ['Odia M-14 | 55 matching asteroids'], 'system drill-down without ore maximum');
like($search->summary, qr/Showing 1-1 sector$/, 'sector summary counts distinct sectors');
$search->begin({ sector => 6 });
$search->clear;
ok(!$search->finish({ ok => 1 }), 'disconnected search ignores late reply');
is_deeply([$search->rows], [], 'disconnect clears results');

# Summaries share the search result view, but have no pages.
ok($search->begin({system => 'Odia', scope => 'visible'}, 'asteroid.summary'), 'summary request accepted');
ok(!$search->finish({ action => 'asteroid.search_result', ok => 1 }), 'wrong reply action ignored');
my $summary = {
    action => 'asteroid.summary_result', ok => 1, scope => 'visible', alliance_id => 1,
    location => { type => 'system', system_id => 22, name => 'Odia' },
    asteroid_count => 4, sector_count => 2, system_count => 1,
    asteroids_with_ore => 3, asteroids_without_ore => 1,
    ores => {
        Ferric => { count => 3, min_percentage => 20, max_percentage => 90, average_percentage => 63.33 },
        Aquean => { count => 1, min_percentage => 20, max_percentage => 20, average_percentage => 20 },
    },
};
ok($search->finish($summary), 'summary reply stored');
like($search->summary, qr/Public \+ alliance data.*Odia.*4 known asteroids.*3 with ore data.*2 recorded sectors/, 'summary identifies coverage and scope');
is_deeply([$search->rows], [
    'Ferric | 3 asteroids | Best 90% | Avg 63.33% | Min 20%',
    'Aquean | 1 asteroid | Best 20% | Avg 20% | Min 20%',
], 'all ore statistics shown');
ok(!defined($search->page('next')) && !defined($search->page('previous')), 'summary not paged');
$search->clear_private;
is_deeply([$search->rows], [], 'identity change drops private summary');
$search->begin({scope => 'visible'}, 'asteroid.summary');
$search->clear_private;
ok(!$search->begin({sector => 5}), 'waits for old private reply');
ok($search->finish($summary), 'discarded private reply releases pending request');
is_deeply([$search->rows], [], 'private reply cannot repopulate view after identity change');

# Public search controls are available even without a player or character.
my $visible = visible_controls(status => 'Connected', player => undef, character => undef);
ok($visible->{'asteroid-panel'} && !$visible->{'asteroid-offline'}, 'guest can search');
$visible = visible_controls(status => 'Disconnected');
ok(!$visible->{'asteroid-panel'} && $visible->{'asteroid-offline'}, 'offline form hidden');
done_testing;
