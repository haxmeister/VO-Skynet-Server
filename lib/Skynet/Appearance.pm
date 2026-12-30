package Skynet::Appearance;

use v5.36;
use Encode qw(encode_utf8);

# Cosmetic, client-reported data. It never grants access or proves identity.
# Player nations are the three faction IDs confirmed in the live game.
sub fields ($data, $prefix = '') {
    my %out;
    my $faction = $data->{$prefix . 'faction_id'};
    $out{$prefix . 'faction_id'} = 0 + $faction
        if defined($faction) && !ref($faction) && $faction =~ /\A[123]\z/;
    my $guild = $data->{$prefix . 'guild_tag'};
    $out{$prefix . 'guild_tag'} = $guild
        if defined($guild) && !ref($guild) && length(encode_utf8($guild)) <= 32
            && $guild !~ /[\p{Cc}\p{Zl}\p{Zp}\[\]]/;
    return %out;
}

# Keep old response shapes when no metadata has been learned yet.
sub clean ($row, $prefix = '') {
    my %fields = fields($row, $prefix);
    delete @$row{map { $prefix . $_ } qw(faction_id guild_tag)};
    @$row{keys %fields} = values %fields;
    return $row;
}

1;
