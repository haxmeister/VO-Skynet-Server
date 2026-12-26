use v5.36;
use utf8;
use Test::More;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Skynet::Desktop::Chat;

my $chat = Skynet::Desktop::Chat->new;

# Supply a trusted incoming chat event with optional alliance ID.
sub event ($channel, $text, $id = undef) {
    return { action => 'chat.message', channel => $channel, sender => { id => 7, name => 'Pilot' },
        text => $text, alliance_id => $id };
}

ok($chat->record(event('public', 'Hello {{literal}} <&> café')), 'public event recorded');
ok($chat->record(event('alliance', 'First alliance', 42)), 'private event recorded');
ok($chat->record(event('alliance', 'Second alliance', 23)), 'different alliance event recorded');
is_deeply([$chat->rows('public')], ['Pilot: Hello {{literal}} <&> café'], 'public rows are literal, without private messages');
is_deeply([$chat->rows('alliance', 42)], ['Pilot: First alliance'], 'private rows restricted to displayed alliance');
is_deeply([$chat->rows('alliance')], [], 'no alliance means no private history');
$chat->retain_alliance(23);
is_deeply([$chat->rows('alliance', 42)], [], 'old alliance history discarded');
is_deeply([$chat->rows('alliance', 23)], ['Pilot: Second alliance'], 'new alliance history retained');
is_deeply([$chat->rows('public')], ['Pilot: Hello {{literal}} <&> café'], 'public history retained on membership change');
ok(!$chat->record(event('alliance', 'Missing alliance')), 'malformed private event rejected');
ok(!$chat->record(event('other', 'Invalid channel')), 'unknown channel ignored');
$chat->clear;
is_deeply([$chat->rows('public')], [], 'identity change clears public history');
is_deeply([$chat->rows('alliance', 23)], [], 'identity change clears private history');
$chat->record(event('public', "Message $_")) for 1..105;
my @rows = $chat->rows('public');
is(scalar @rows, 100, 'history is bounded');
is($rows[0], 'Pilot: Message 6', 'oldest rows discarded');
is($rows[-1], 'Pilot: Message 105', 'latest chat preserved');
done_testing;
