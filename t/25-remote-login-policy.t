use v5.36;
use Test::More;
use Skynet::RPC::Account;

# Test the public admission policy without a database or socket.
{
    package Local::Server;
    sub new ($class, $development) { bless { development => $development }, $class }
    sub development_accounts ($self) { $self->{development} }
}
{
    package Local::Client;
    sub new ($class) { bless { data => {} }, $class }
    sub authenticated ($self) { 0 }
    sub player ($self) { undef }
    sub data ($self) { $self->{data} }
    sub send_message ($self, $message) { $self->{reply} = $message }
}
{
    package Local::Account;
    use parent -norequire, 'Skynet::RPC::Account';
    sub _request ($self, $client, $action, $params, $success, $settled = undef) {
        push @{ $self->{requests} }, [$action, $params];
    }
}
my $server = Local::Server->new(0);
my $rpc = Local::Account->new(server => $server);
my $client = Local::Client->new;
my $message = { username => 'Owner', password => 'TestPass10', managed_only => 0,
    character_name => 'Pilot', vo_character_id => 12345 };
$rpc->rpc_register($client, $message);
ok(!$client->{reply}{ok}, 'public game signup refused');
ok(!$rpc->{requests}, 'signup not dispatched to worker');
$rpc->rpc_login($client, { username => 'Owner', password => 'TestPass10', character_name => 'Pilot' });
is($client->{reply}{error}, 'VO character ID required', 'public login requires permanent identity');
for my $invalid (undef, 0, -1, 1.5, [], '1000000000000000') {
    $rpc->rpc_login($client, { %$message, vo_character_id => $invalid });
    is($client->{reply}{error}, 'Invalid VO character ID', 'invalid VO ID refused');
}
ok(!$rpc->{requests}, 'invalid logins not dispatched');
$rpc->rpc_login($client, { %$message, password => 'x' x 257 });
is($client->{reply}{error}, 'Invalid username or password', 'oversized public password denied');
ok(!$rpc->{requests}, 'oversized password not dispatched');
$client->data->{identity_pending} = 1;
$rpc->rpc_login($client, $message);
is($client->{reply}{error}, 'Identity request pending', 'pending login cannot enqueue more work');
delete $client->data->{identity_pending};
$rpc->rpc_login($client, $message);
is_deeply($rpc->{requests}[0], ['account.login', {
    username => 'Owner', password => 'TestPass10', managed_only => 1, require_vo_id => 1,
    character_name => 'Pilot', vo_character_id => 12345,
}], 'public login forces website ownership independently of wire flag');
for (1..9) {
    $rpc->rpc_login($client, { %$message, username => 'OWNER' });
}
is(scalar @{ $rpc->{requests} }, 10, 'ten case-insensitive attempts reach worker');
$rpc->rpc_login($client, $message);
is($client->{reply}{error}, 'Too many login attempts; retry later', 'remote login rate limited');
is(scalar @{ $rpc->{requests} }, 10, 'rate limited request not dispatched');

my $other = Local::Account->new(server => $server);
for my $i (1..60) {
    ok($other->_allow_remote_login("Player$i", 100), "global limit admits attempt $i");
}
ok(!$other->_allow_remote_login('NewPlayer', 159), 'global rate limit enforced across usernames');
ok($other->_allow_remote_login('NewPlayer', 160), 'global rate limit resets at window boundary');
ok($other->_allow_remote_login('Player1', 160), 'username counts reset with window');

# Loopback development behavior is untouched, including short test credentials.
my $dev = Local::Server->new(1);
my $local = Local::Account->new(server => $dev);
$local->rpc_register($client, { username => 'Local', password => 'x' });
$local->rpc_login($client, { username => 'Local', password => 'x', managed_only => 1 });
is_deeply($local->{requests}, [
    ['account.register', { username => 'Local', password => 'x' }],
    ['account.login', { username => 'Local', password => 'x' }],
], 'loopback test signup and login unchanged');

done_testing;
