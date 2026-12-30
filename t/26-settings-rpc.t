use v5.36;
use Test::More;
use Skynet::Settings;
use Skynet::RPC;
use Skynet::RPC::Settings;
use Skynet::Character;
use Skynet::Player;
use JSON::PP ();

{
    package Local::Database;
    sub request ($self, $operation, $params, $callback, $settled) {
        $self->{pending} = [$operation, $params, $callback];
    }
}
{
    package Local::Server;
    sub database ($self) { $self->{database} }
    sub credential_change_pending ($self, $id) { $self->{credential_pending} }
    sub character_retirement_pending ($self, $id) { $self->{retirement_pending} }
}
{
    package Local::Client;
    sub data ($self) { $self->{data} }
    sub player ($self) { $self->{data}{player} }
    sub character ($self) { $self->{data}{character} }
    sub authenticated ($self) { defined $self->player }
    sub is_closed ($self) { $self->{closed} }
    sub send_message ($self, $message) { push @{ $self->{sent} }, $message }
}
my $db = bless {}, 'Local::Database';
my $server = bless { database => $db }, 'Local::Server';
my $rpc = Skynet::RPC->new(settings => Skynet::RPC::Settings->new(server => $server));
my $client = bless { data => {}, sent => [] }, 'Local::Client';

sub dispatch (%message) { $rpc->dispatch($client, \%message) }
dispatch(action => 'settings.get');
is($client->{sent}[-1]{error}, 'Login required', 'anonymous read denied');
$client->data->{player} = Skynet::Player->new(id => 7, username => 'Pilot');
dispatch(action => 'settings.get');
is($client->{sent}[-1]{error}, 'Game login required', 'account-only session denied');
$client->data->{character} = Skynet::Character->new(id => 12, player_id => 7, name => 'Pilot');
$client->data->{game_session} = 1;
dispatch(action => 'settings.get', player_id => 99, character_id => 22);
is($client->{sent}[-1]{error}, 'Unexpected settings field', 'cannot forge RPC identity');
ok(!$db->{pending}, 'invalid reads never reach worker');

dispatch(action => 'settings.get');
my ($op, $params, $cb) = @{ $db->{pending} };
is($op, 'settings.get', 'read dispatches trusted operation');
is_deeply($params, { player_id => 7, character_id => 12 }, 'identity from connection only');
dispatch(action => 'settings.get');
is($client->{sent}[-1]{error}, 'Identity request pending', 'overlapping requests do not replace pending read');
my $snapshot = { character_id => 12, account => Skynet::Settings::defaults('account'),
    character => Skynet::Settings::defaults('character') };
$cb->({ ok => 1, result => $snapshot });
is_deeply($client->{sent}[-1], { action => 'settings.get_result', ok => 1, %$snapshot }, 'read returns both scopes');

dispatch(action => 'settings.get');
(undef, undef, $cb) = @{ $db->{pending} };
delete $client->data->{identity_pending}; # Account logout invalidates the request.
my $count = scalar @{ $client->{sent} };
$cb->({ ok => 1, result => $snapshot });
is(scalar @{ $client->{sent} }, $count, 'late read dropped when identity changes');
delete $db->{pending};
dispatch(action => 'settings.set', name => 'show_public_chat', value => 0);
dispatch(action => 'private.settings.set', name => 'show_public_chat', value => 0);
ok(!$db->{pending}, 'no game write handler');
$server->{credential_pending} = 1;
dispatch(action => 'settings.get');
is($client->{sent}[-1]{error}, 'Game credentials are being changed; retry', 'existing credential guard applies');

delete $server->{credential_pending};
$server->{retirement_pending} = 1;
dispatch(action => 'settings.get');
is($client->{sent}[-1]{error}, 'Character retirement change pending; retry', 'pending retirement blocks character work');
ok(!$db->{pending}, 'pending retirement does not submit work');
delete $server->{retirement_pending};

my $defaults = Skynet::Settings::defaults('account');
$defaults->{show_public_chat} = 0;
is(Skynet::Settings::defaults('account')->{show_public_chat}, 1, 'default map cannot be modified by caller');
for my $case ([JSON::PP::false(), 0], [JSON::PP::true(), 1], [0, 0], [1, 1]) {
    my ($value, $expected) = @$case;
    is_deeply([Skynet::Settings::normalize('account', 'show_public_chat', $value)],
        [$expected, undef], 'supported booleans normalized');
}
for my $value (undef, [], {}, 'off', 2) {
    is_deeply([Skynet::Settings::normalize('account', 'show_public_chat', $value)],
        [undef, 'Setting value must be 0 or 1'], 'invalid value rejected');
}
done_testing;
