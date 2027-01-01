use v5.36;
use Test::More;
use FindBin;
use JSON::PP qw(decode_json);

# Read a source or documentation file relative to this checkout.
sub read_file ($path) {
    open my $fh, '<:raw', "$FindBin::Bin/../$path" or die "Cannot read $path: $!";
    local $/;
    return <$fh>;
}

# Collect the public rpc_ handlers, grouped by their registered category.
my $server = read_file('lib/Skynet/Server.pm');
my %rpc;
while ($server =~ /^\s*(\w+)\s*=>\s*Skynet::RPC::(\w+)->new\(/mg) {
    my ($category, $module) = ($1, $2);
    my $source = read_file("lib/Skynet/RPC/$module.pm");
    $rpc{"$category.$_"} = 1 for $source =~ /^sub rpc_(\w+)\s*\(/mg;
}
ok(keys(%rpc), 'found registered RPC handlers');

my $doc = read_file('docs/api.md');
my %events = ('chat.message' => 1, 'sighting.reported' => 1, 'sighting.invalidated' => 1, 'presence.changed' => 1, 'presence.invalidated' => 1, 'standing.changed' => 1, 'standing.invalidated' => 1, 'settings.invalidated' => 1);
my %documented = map { $_ => 1 } $doc =~ /^### (\w+\.\w+)$/mg;
is_deeply([sort keys %documented], [sort keys %rpc, keys %events],
    'API reference lists every implemented RPC and event');

# Validate each complete JSON example and require an example for every action.
my %replies = map { $_ . '_result' => 1 } keys %rpc;
delete @replies{qw(system.ping_result system.database_ping_result)};
$replies{'system.pong'} = $replies{'system.database_pong'} = 1;
my (%examples, $count);
while ($doc =~ /^```json\s*\n(.*?)^```[ \t]*$/msg) {
    my $message = eval { decode_json($1) };
    ++$count;
    my $action = ref($message) eq 'HASH' ? $message->{action} : undef;
    ok(defined($action) && !ref($action)
        && ($rpc{$action} || $events{$action} || $replies{$action}),
        "JSON example $count has a known action");
    $examples{$action} = 1 if defined $action && !ref($action);
}
ok($count, 'found JSON examples');
for my $action (sort keys %rpc, keys %events) {
    ok($examples{$action}, "$action has a JSON example");
}

done_testing;
