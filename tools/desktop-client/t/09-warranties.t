use v5.36;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Skynet::Desktop::Standings;

my $cache = Skynet::Desktop::Standings->new;
$cache->set_access(1, 1, 0, 1);
ok($cache->can_read && !$cache->can_write && $cache->can_warranty_write, 'warranty editing independent of standing editing');
is(Skynet::Desktop::Standings::duration_seconds('24d'), 2073600, 'days');
is(Skynet::Desktop::Standings::duration_seconds(' 2H '), 7200, 'hours');
is(Skynet::Desktop::Standings::duration_seconds('30m'), 1800, 'minutes');
is(Skynet::Desktop::Standings::duration_seconds('60s'), 60, 'seconds');
is(Skynet::Desktop::Standings::duration_seconds('60'), 60, 'bare seconds');
for my $value ('0', '-1', '1.5d', '1w', '3651d', '1000000000', '') {
    is(Skynet::Desktop::Standings::duration_seconds($value), undef, "invalid duration '$value'");
}
my $now = 1760000000;
my $one = { name => 'Pilot One', standing => 'kos', note => 'Base note', warranty_expires_at => $now + 3601 };
my $two = { name => 'Pilot Two', standing => undef, note => '', warranty_expires_at => $now + 60 };
my $three = { name => 'Pilot Three', standing => 'ally', note => '' };
is_deeply($cache->begin, {}, 'load current alliance');
ok($cache->finish({ ok => 1, alliance_id => 1, revision => 8, server_time => $now,
    records => [$one, $two, $three], next_after => undef }), 'combined cache accepted');
cmp_ok(abs($cache->server_now - $now), '<=', 1, 'server time anchor used instead of local wall clock');
is($cache->effective_status('PILOT ONE', $now), 'protected', 'protection overrides KOS locally');
is($cache->warranty_remaining('pilot one', $now), 3601, 'remaining seconds');
is($cache->effective_status('Pilot One', $now + 3601), 'kos', 'base restored exactly at expiry');
is($cache->warranty_remaining('Pilot One', $now + 3601), 0, 'expired remaining time zero');
is($cache->effective_status('Pilot Two', $now), 'protected', 'warranty without base recognized');
is($cache->effective_status('Pilot Two', $now + 60), 'unknown', 'expired warranty without base unknown');
is($cache->effective_status('Pilot Three', $now), 'ally', 'standing without warranty unchanged');
is($cache->warranty_remaining('Pilot Three', $now), undef, 'no warranty');
is($cache->effective_status('Missing', $now), 'unknown', 'unknown pilot');
is_deeply([$cache->rows('one', $now)], ['Pilot One | PROTECTED (1h 1s remaining) | Base: KOS | Base note'],
    'active warranty and base visible in row');
is_deeply([$cache->rows('one', $now + 3601)], ['Pilot One | KOS | Warranty expired | Base note'],
    'expired warranty and fallback visible without any event');
is_deeply([$cache->rows('two', $now + 60)], ['Pilot Two | UNKNOWN | Warranty expired'],
    'expired warranty-only visible');
my $renewed = { %$one, warranty_expires_at => $now + 7200 };
ok($cache->changed({ alliance_id => 1, revision => 9, server_time => $now, name => 'Pilot One', record => $renewed }),
    'renewal updates cache');
is($cache->warranty_remaining('Pilot One', $now + 3601), 3599, 'renewal extends live protection');
my $revoked = { name => 'Pilot One', standing => 'kos', note => 'Base note' };
ok($cache->changed({ alliance_id => 1, revision => 10, server_time => $now, name => 'Pilot One', record => $revoked }),
    'revoke updates cache');
is($cache->effective_status('Pilot One', $now), 'kos', 'revoked warranty immediately exposes base standing');
$cache->set_access(1, 0, 0, 1);
ok(!$cache->lookup('Pilot Two') && $cache->can_warranty_write, 'write-only retains no private record');
is($cache->effective_status('Pilot Two', $now), 'unknown', 'revoked reader cannot display cached protection');
$cache->clear;
ok(!$cache->can_warranty_write, 'disconnect clears grants');
done_testing;
