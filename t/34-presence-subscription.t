use v5.36;
use Test::More;
use Skynet::Presence;
use Skynet::RPC::Presence;
use Skynet::RPC::Alliance;
use Skynet::Character;
use Skynet::Player;
use Skynet::Web::Accounts;

# Controllable worker and in-memory peers exercise real RPC authorization,
# subscription and invalidation code without OS-specific dependencies.
{
    package Local::Worker;
    sub request ($self, $op, $params, $cb, $settled = undef) {
        push @{ $self->{pending} }, [$op, $params, $cb, $settled];
        return 1;
    }
    sub take ($self) { shift @{ $self->{pending} } }
}
{
    package Local::Peer;
    sub new ($class, $id, $alliance, $admin, $game = 1) {
        bless { data => {
            player => Skynet::Player->new(id => $id, username => "user$id"),
            character => Skynet::Character->new(id => $id, player_id => $id, name => "Pilot $id",
                alliance_id => $alliance, admin_character_id => $admin),
            game_session => $game,
        }, output => [] }, $class;
    }
    sub character ($self) { $self->{data}{character} }
    sub player ($self) { $self->{data}{player} }
    sub authenticated ($self) { !!$self->player }
    sub data ($self) { $self->{data} }
    sub is_closed ($self) { !!$self->{closed} }
    sub close ($self) { $self->{closed} = 1 }
    sub send_message ($self, $message) {
        die "Broken peer" if $self->{broken};
        push @{ $self->{output} }, $message;
        return 1;
    }
    sub take ($self) { shift @{ $self->{output} } }
}
{
    package Local::Server;
    sub new ($class) {
        my $self = bless { clients => [], worker => bless({pending => []}, 'Local::Worker'), rows => {} }, $class;
        $self->{presence} = Skynet::Presence->new(server => $self);
        return $self;
    }
    sub _presence_connections ($self) { @{ $self->{clients} } }
    sub presence ($self) { $self->{presence} }
    sub database ($self) { $self->{worker} }
    sub credential_change_pending ($self, $id) { 0 }
    sub character_removal_pending ($self, $id) { 0 }
    sub alliance_id ($self, $client) {
        return if $client->{paused} || !$client->character;
        return $client->character->alliance_id;
    }
    sub alliance_presence ($self, $alliance) { [values %{ $self->{rows}{$alliance} // {} }] }
    sub active_character ($self, $id) {
        for my $client ($self->_presence_connections) {
            return $client->character if $client->character && $client->character->id == $id;
        }
        return;
    }
}
my $server = Local::Server->new;
my $presence = $server->presence;
my $rpc = Skynet::RPC::Presence->new(server => $server);
my $alliance = Skynet::RPC::Alliance->new(server => $server);
my ($admin, $member, $foreign, $unallied, $desktop) = map { Local::Peer->new(@$_) }
    ([1,1,1], [2,1,1], [3,2,3], [4,undef,undef], [5,1,1,0]);
push @{ $server->{clients} }, $admin, $member, $foreign, $unallied, $desktop;

sub row ($id, $sector = undef) {
    return { id => $id, name => "Pilot $id", sector => $sector, updated_at => defined($sector) ? 123 : undef };
}
sub change ($alliance_id, $id, $row) {
    if ($row) { $server->{rows}{$alliance_id}{$id} = $row }
    else { delete $server->{rows}{$alliance_id}{$id} }
    $presence->refresh;
}
sub subscribe_request ($client) {
    $rpc->rpc_subscribe($client, { alliance_id => 999 });
    my $request = $server->database->take;
    is($request->[0], 'alliance.authorize', 'subscribe checks worker');
    is($request->[1]{alliance_id}, $client->character->alliance_id, 'ignores caller alliance selector');
    is($request->[1]{permission}, 'presence_read', 'checks presence grant');
    return $request;
}
sub authorized ($request) {
    $request->[2]->({ok => 1, result => {alliance_id => $request->[1]{alliance_id}}});
}
sub subscribe ($client) {
    authorized(subscribe_request($client));
    my $reply = $client->take;
    is($reply->{action}, 'presence.subscribe_result', 'subscription result');
    ok($reply->{ok}, 'subscription allowed');
    return $reply;
}
sub delta ($peer, $revision, $id, $row, $label) {
    is_deeply($peer->take, { action => 'presence.changed', alliance_id => $peer->character->alliance_id,
        revision => $revision, character_id => $id, character => $row }, $label);
}
sub empty ($peer, $label) { is_deeply($peer->{output}, [], $label) }
sub invalidated ($peer, $retry) {
    is_deeply($peer->take, { action => 'presence.invalidated', retry => $retry }, 'data-free access invalidation');
}

change(1, 1, row(1, 5));
change(1, 2, row(2));
change(2, 3, row(3, 6));
my $snapshot = subscribe($admin);
is_deeply($snapshot->{characters}, [row(1,5), row(2)], 'snapshot only own alliance, ordered by name');
is($snapshot->{revision}, 0, 'initial revision');
is(subscribe($foreign)->{alliance_id}, 2, 'foreign alliance has separate roster');
$rpc->rpc_subscribe($unallied, {});
ok(!$unallied->take->{ok}, 'unallied denied');
$rpc->rpc_subscribe($desktop, {});
ok(!$desktop->take->{ok}, 'desktop subscription not yet enabled');
my $rejected = subscribe_request($member);
$rejected->[2]->({ok => 0, error => 'Alliance permission required: presence_read'});
ok(!$member->take->{ok}, 'missing permission denied');
change(1, 2, row(2, 7));
delta($admin, 1, 2, row(2,7), 'location delta delivered');
empty($member, 'denied member gets no location');
empty($foreign, 'other alliance gets no location');
empty($unallied, 'unallied gets no location');
empty($desktop, 'manual-only desktop gets no location');
change(1, 2, row(2, 7));
empty($admin, 'unchanged effective row sends nothing');
my $member_base = subscribe($member);
is($member_base->{revision}, 1, 'new subscriber gets matching base revision');
change(1, 2, row(2, 8));
delta($admin, 2, 2, row(2,8), 'existing subscriber receives move');
delta($member, 2, 2, row(2,8), 'new subscriber receives same move');

# Permission writes stop delivery BEFORE the worker responds. An old
# authorization arriving during the write cannot restore access.
my $old_auth = subscribe_request($member);
$alliance->rpc_permission_revoke($admin, {target_character_id => 2, permission => 'presence_read'});
my $write = $server->database->take;
is($write->[0], 'alliance.permission_revoke', 'game permission write submitted');
invalidated($member, 0);
authorized($old_auth);
ok(!$member->take->{ok}, 'stale subscription authorization rejected');
change(1, 1, row(1,9));
delta($admin, 3, 1, row(1,9), 'other watcher continues while write pending');
empty($member, 'revocation pending blocks location delivery');
$rpc->rpc_list($member, {});
ok(!$member->take->{ok}, 'manual read also blocked during change');
$write->[3]->({ok => 1}, 1);
invalidated($member, 1);
$write->[2]->({ok => 1, result => {}});
ok($admin->take->{ok}, 'permission RPC confirmed');
my $denied = subscribe_request($member);
$denied->[2]->({ok => 0, error => 'Alliance permission required: presence_read'});
ok(!$member->take->{ok}, 'reauthorization refused');
change(1, 1, row(1,10));
delta($admin, 4, 1, row(1,10), 'admin remains live');
empty($member, 'revoked permission stays blocked');

# The actual website entry point uses the same pause and settlement.
my $web = Skynet::Web::Accounts->new(server => $server);
my $token = $web->_issue(1);
my $web_reply;
$web->alliance_permission_grant($token, {character_id => 1, target_character_id => 2, permission => 'presence_read'},
    sub ($reply) { $web_reply = $reply });
my $preflight = $server->database->take;
is($preflight->[0], 'alliance.status', 'website checks administrator and membership first');
$preflight->[2]->({ok => 1, result => {alliance => {id => 1, role => 'administrator', permissions => ['presence_read']},
    members => [{id => 1, role => 'administrator'}, {id => 2, role => 'member'}]}});
$write = $server->database->take;
is($write->[0], 'alliance.permission_grant', 'website permission write submitted');
invalidated($member, 0);
$write->[3]->({ok => 1}, 1);
invalidated($member, 1);
$write->[2]->({ok => 1, result => {}});
ok($web_reply->{ok}, 'website grant confirmed');
is(subscribe($member)->{revision}, 4, 'fresh permission gets current snapshot');

# Membership pause/rejoin and offline tombstones are private and ordered.
$member->{paused} = 1;
$presence->invalidate_character(2, 0);
invalidated($member, 0);
change(1, 2, undef);
delta($admin, 5, 2, undef, 'membership pause removes old roster row');
$member->{paused} = 0;
$member->character->set_membership({id => 2, admin_character_id => 3});
$presence->invalidate_character(2, 1);
invalidated($member, 1);
change(2, 2, row(2,8));
delta($foreign, 1, 2, row(2,8), 'new alliance sees member');
is(subscribe($member)->{alliance_id}, 2, 'new alliance subscription');
change(1, 1, row(1,11));
delta($admin, 6, 1, row(1,11), 'old alliance still updates');
empty($member, 'old alliance never leaks after change');
change(2, 2, undef);
delta($foreign, 2, 2, undef, 'offline tombstone');
delta($member, 2, 2, undef, 'same subscription sees tombstone');
$member->{broken} = 1;
change(2, 3, row(3,11));
ok($member->is_closed, 'broken subscriber closed');
delta($foreign, 3, 3, row(3,11), 'broken peer cannot disrupt another recipient');
empty($admin, 'other alliance never receives foreign deltas');

done_testing;
