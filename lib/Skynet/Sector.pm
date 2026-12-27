package Skynet::Sector;

use v5.36;

# Vendetta Online uses 256 sector IDs per system, in a 16-by-16 grid.
# The system order was checked against the original voce universe.json map.
my @systems = (
    undef, 'Sol II', 'Betheshee', 'Geira Rutilus', 'Deneb', 'Eo',
    'Cantus', 'Metana', 'Setalli Shinas', 'Itan', 'Pherona',
    'Artana Aquilus', 'Divinia', 'Jallik', 'Edras', 'Verasi',
    'Pelatus', 'Bractus', 'Nyrius', 'Dau', 'Sedina', 'Azek',
    'Odia', 'Latos', 'Arta Caelestis', 'Ukari', 'Helios', 'Initros',
    'Pyronis', 'Rhamus', 'Dantia', undef, undef, 'Unknown',
);
my %system_ids = map { lc($systems[$_]) => $_ }
    grep { defined $systems[$_] } 1 .. $#systems;
$system_ids{solii} = 1; # Older Flyboy/voce spelling.

# Check a positive numeric sector ID without assuming every system is mapped.
sub _numeric_id ($value) {
    return defined($value) && !ref($value)
        && $value =~ /\A[1-9][0-9]{0,9}\z/ && $value <= 2147483647;
}

# Return the sector ID for a number or a named location such as Odia M-14.
sub id ($location) {
    return unless defined($location) && !ref($location) && length($location) <= 80;
    $location =~ s/\A\s+|\s+\z//g;
    return 0 + $location if _numeric_id($location);
    my ($system, $column, $row) = $location =~ /\A(.+?)[\s-]+([A-P])\s*-?\s*(1[0-6]|[1-9])\z/i;
    return unless defined $row;
    $system =~ s/\s+/ /g;
    my $system_id = $system_ids{lc $system} or return;
    return ($system_id - 1) * 256 + ($row - 1) * 16 + ord(uc($column)) - ord('A') + 1;
}

# Convert a numeric sector ID into a system name and map grid coordinates.
sub name ($sector) {
    return unless _numeric_id($sector);
    my $zero = $sector - 1;
    my $system_id = int($zero / 256) + 1;
    return if $system_id > $#systems || !defined($systems[$system_id]);
    my $column = chr(ord('A') + $zero % 16);
    my $row = int(($zero % 256) / 16) + 1;
    return "$systems[$system_id] $column-$row";
}

# Display a known name, or retain the numeric ID for an unmapped system.
sub label ($sector) {
    return name($sector) // "Sector $sector";
}

1;
