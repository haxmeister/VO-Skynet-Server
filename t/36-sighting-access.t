use v5.36;
use Test::More;
use Skynet::RPC::Sighting;
use Skynet::Character;
use Skynet::Player;

# Exercise delayed worker replies without requiring a network or SQLite.
{
    package Local::Worker;
    sub request ($self, $operation, $params, $callback) {
        push @{ $self->{pending} }, [$operation, $params, $callback];
    }
    sub take ($self) { shift @{ $self->{pending} } }
}
{
    package Local::Server;
    sub new ($class) { bless { db => bless({pending => []}, 'Local::Worker') }, $class }
    sub database ($self) { $self->{db} }
    sub alliance_id ($self, $peer) { $peer->character ? $peer->character->alliance_id : undef }
    sub character_removal_pending ($self, $id) { 0 }
    sub credential_change_pending ($self, $id) { 0 }
    sub sighting_access_pending ($self, $peer) { !!$peer->{paused} }
    sub broadcast ($self, $message, %filter) { push @{ $self->{events} }, [$message, \%filter] }
}
{
    package Local::Peer;
    sub new ($class, $alliance) {
        bless {data => {
            player => Skynet::Player->new(id => 7, username => 'Member'),
            character => Skynet::Character->new(id => 9, player_id => 7, name => 'Pilot',
                alliance_id => $alliance, admin_character_id => 10),
            game_session => 1, location => {sector => 5597},
        }, messages => []}, $class;
    }
    sub player ($self) { $self->{data}{player} }
    sub character ($self) { $self->{data}{character} }
    sub authenticated ($self) { !!$self->player }
    sub data ($self) { $self->{data} }
    sub is_closed ($self) { !!$self->{closed} }
    sub send_message ($self, $message) { push @{ $self->{messages} }, $message }
    sub take ($self) { shift @{ $self->{messages} } }
}
my $server = Local::Server->new;
my $rpc = Skynet::RPC::Sighting->new(server => $server);
my $peer = Local::Peer->new(5);

$rpc->rpc_access($peer, {alliance_id => 99, character_id => 99});
my ($op, $params, $cb) = @{ $server->database->take };
is($op, 'alliance.sighting_access', 'worker reads both grants');
is_deeply($params, {player_id => 7, character_id => 9}, 'trusted identity, not supplied selectors');
$cb->({ok => 1, result => {alliance_id => 5, can_report => 0, can_receive => 1}});
is_deeply($peer->take, {action => 'sighting.access_result', ok => 1, alliance_id => 5,
    can_report => 0, can_receive => 1}, 'independent grants');
$rpc->rpc_access($peer, {});
(undef, undef, $cb) = @{ $server->database->take };
$peer->data->{sighting_watch} = {}; # invalidation replaces token
$cb->({ok => 1, result => {alliance_id => 5, can_report => 1, can_receive => 1}});
ok(!$peer->take->{ok}, 'stale worker reply cannot restore access');
$peer->{paused} = 1;
$rpc->rpc_access($peer, {});
ok(!$peer->take->{ok}, 'access blocked during permission mutation');
$rpc->rpc_report($peer, {name => 'Visitor', sector => 5597});
ok(!$peer->take->{ok}, 'reports also paused');
is($server->database->take, undef, 'no worker traffic while paused');
$peer->{paused} = 0;

my $unallied = Local::Peer->new(undef);
$rpc->rpc_access($unallied, {});
(undef, undef, $cb) = @{ $server->database->take };
$cb->({ok => 1, result => {alliance_id => undef, can_report => 0, can_receive => 0}});
is_deeply($unallied->take, {action => 'sighting.access_result', ok => 1,
    alliance_id => undef, can_report => 0, can_receive => 0}, 'unallied watch is valid');
ok($unallied->data->{sighting_watch}, 'retains the watch for future alliance membership');
$rpc->rpc_report($peer, {name => 'Visitor', sector => 5597, vo_character_id => 321});
($op, $params, $cb) = @{ $server->database->take };
is($op, 'alliance.authorize', 'report still checks authorization');
is_deeply($params, {player_id => 7, character_id => 9, alliance_id => 5,
    permission => 'sighting_report', receive_permission => 'sighting_receive'}, 'both grants enforced on report');
$peer->{paused} = 1;
$cb->({ok => 1, result => {alliance_id => 5, character_ids => [8]}});
ok(!$peer->take->{ok}, 'in-flight report blocked by pending access change');
ok(!$server->{events}, 'no stale broadcast');
$peer->{paused} = 0;
$rpc->rpc_report($peer, {name => 'Visitor', sector => 5597, vo_character_id => 321});
(undef, undef, $cb) = @{ $server->database->take };
$cb->({ok => 1, result => {alliance_id => 5, character_ids => [8]}});
ok($peer->take->{ok}, 'report succeeds after current authorization');
my ($message, $filter) = @{ $server->{events}[0] };
is($message->{vo_character_id}, 321, 'optional observed ID included');
is($message->{observer}{id}, 9, 'observer identity is the sender');
is_deeply($filter, {alliance => 5, character_ids => [8]}, 'broadcast scoped to permitted members');
done_testing;
