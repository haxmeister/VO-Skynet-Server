use v5.36;
use Test::More;
use Skynet::RPC::Sighting;

# Exercise the actual batch handler without a database or event loop.
{
    package Local::SightingServer;
    sub sighting_access_pending ($self, $client) { $self->{pending} }
    sub broadcast ($self, $event, %filter) { push @{ $self->{events} }, [$event, \%filter] }

    package Local::SightingObserver;
    sub display_identity ($self) { { id => 9, name => 'Scout' } }

    package Local::SightingClient;
    sub data ($self) { $self->{data} }
    sub send_message ($self, $message) { $self->{reply} = $message }

    package Local::SightingRPC;
    use parent 'Skynet::RPC::Sighting';
    sub _require_game ($self, $client, $action) { bless {}, 'Local::SightingObserver' }
    sub _alliance_request ($self, $client, $action, $permission, $receive, $success) {
        ++$self->{checks};
        die 'wrong permissions' unless $permission eq 'sighting_report' && $receive eq 'sighting_receive';
        $client->data->{location}{sector} = 6 if $self->{jump};
        my $result = $self->{deny} ? {ok => 0, error => 'Denied'}
            : $success->($client, { alliance_id => 5, character_ids => [10, 11] });
        $self->_reply($client, $action, %$result);
    }
}

my $server = bless { events => [] }, 'Local::SightingServer';
my $client = bless { data => { location => {sector => 5, sector_faction_id => 3} } }, 'Local::SightingClient';
my $rpc = bless { server => $server, checks => 0 }, 'Local::SightingRPC';
my $players = [{vo_character_id => 321, name => 'Visitor', faction_id => 1, guild_tag => 'TAG'},
    {vo_character_id => 322, name => 'Another'}];
my $request = { sector => 5, players => $players };
$rpc->rpc_report_batch($client, $request);
is_deeply($client->{reply}, { action => 'sighting.report_batch_result', ok => 1 }, 'batch succeeds');
is($rpc->{checks}, 1, 'one authorization for both contacts');
is(scalar @{ $server->{events} }, 2, 'both normal events delivered');
my ($first, $filter) = @{ $server->{events}[0] };
is_deeply($filter, { alliance => 5, character_ids => [10,11] }, 'authorized recipients only');
is_deeply([@$first{qw(action name faction_id guild_tag sector_faction_id vo_character_id sector)}],
    ['sighting.reported', 'Visitor', 1, 'TAG', 3, 321, 5], 'appearance fields and sector from connection');
is_deeply($first->{observer}, {id => 9, name => 'Scout'}, 'server identity');
$server->{events} = [];
for my $invalid (
    {sector => 5, players => []},
    {sector => 5, players => [($players->[0]) x 65]},
    {sector => 5, players => [($players->[0]) x 2]},
    {sector => 6, players => $players},
    {sector => 5, players => [$players->[0], {name => 'Missing ID'}]},
) {
    $rpc->rpc_report_batch($client, $invalid);
    ok(!$client->{reply}{ok}, 'reject invalid batch');
}
is($rpc->{checks}, 1, 'invalid batches do not authorize');
is_deeply($server->{events}, [], 'invalid batches never publish partial results');
$rpc->{deny} = 1;
$rpc->rpc_report_batch($client, $request);
ok(!$client->{reply}{ok}, 'permission denied');
$rpc->{deny} = 0;
$rpc->{jump} = 1;
$rpc->rpc_report_batch($client, $request);
ok(!$client->{reply}{ok}, 'location change during authorization rejected');
is_deeply($server->{events}, [], 'denied or stale batch never published');
done_testing;
