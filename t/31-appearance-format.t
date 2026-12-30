use v5.36;
use Test::More;
use Skynet::Appearance;
use Skynet::Character;

is_deeply({Skynet::Appearance::fields({faction_id => 1, guild_tag => 'ITO'})},
    {faction_id => 1, guild_tag => 'ITO'}, 'valid display fields');
is_deeply({Skynet::Appearance::fields({faction_id => '3', guild_tag => ''})},
    {faction_id => 3, guild_tag => ''}, 'no guild is distinct from unknown');
for my $invalid (undef, 0, -1, 4, '1.5', '01', [], {}) {
    is_deeply({Skynet::Appearance::fields({faction_id => $invalid})}, {}, 'unknown or invalid faction omitted');
}
for my $invalid (undef, [], {}, "BAD\x7f", "BAD\n", '[TAG]', "A" x 33) {
    is_deeply({Skynet::Appearance::fields({guild_tag => $invalid})}, {}, 'malformed tag omitted');
}
is_deeply(Skynet::Appearance::clean({id => 1, faction_id => undef, guild_tag => undef}),
    {id => 1}, 'older identity shape remains unchanged');
is_deeply(Skynet::Appearance::clean({invited_by => 'Leader', invited_by_faction_id => 2,
    invited_by_guild_tag => 'TAG'}, 'invited_by_'),
    {invited_by => 'Leader', invited_by_faction_id => 2, invited_by_guild_tag => 'TAG'}, 'inviter metadata');
my $character = Skynet::Character->new(id => 10, player_id => 8, name => 'Pilot',
    vo_character_id => 12345, faction_id => 2, guild_tag => 'FAMY');
is_deeply($character->as_hash, {id => 10, player_id => 8, name => 'Pilot',
    vo_character_id => 12345, faction_id => 2, guild_tag => 'FAMY'}, 'login identity carries appearance');
is_deeply($character->display_identity, {id => 10, name => 'Pilot', faction_id => 2, guild_tag => 'FAMY'},
    'display identity includes no account or VO ID');
done_testing;
