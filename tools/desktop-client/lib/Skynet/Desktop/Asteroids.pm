package Skynet::Desktop::Asteroids;

use v5.36;
use Skynet::Sector;

# Keep public search results and the exact filters that produced them.
sub new ($class) {
    return bless { pending => undef, query => undef, result => undef }, $class;
}

# Forget all results and requests when disconnecting from a server.
sub clear ($self) {
    @{$self}{qw(pending query result)} = (undef, undef, undef);
}

# Record the filters for a new or paged search; allow only one request at a time.
sub begin ($self, $query) {
    return 0 if $self->{pending};
    $self->{pending} = { %$query };
    return 1;
}

# Apply the matching reply; preserve the old page if the search failed.
sub finish ($self, $reply) {
    my $query = delete $self->{pending} or return 0;
    if ($reply->{ok}) {
        $self->{query} = $query;
        $self->{result} = $reply;
    }
    return 1;
}

# Return the next or previous page using the original search filters.
sub page ($self, $direction) {
    return if $self->{pending} || !$self->{result};
    my $result = $self->{result};
    my $offset = $direction eq 'next' ? $result->{next_offset}
        : $result->{offset} > 0 ? $result->{offset} - 50 : undef;
    return unless defined $offset;
    $offset = 0 if $offset < 0;
    return { %{ $self->{query} }, offset => $offset };
}

# Report current page and filters so changing the form cannot mislabel old results.
sub summary ($self) {
    return 'Searching...' if $self->{pending};
    return 'Enter a system or sector, or choose an ore to search.' unless $self->{result};
    my ($result, $query) = @{$self}{qw(result query)};
    my @filters;
    if (defined $query->{system}) {
        my $system_id = Skynet::Sector::system_number($query->{system});
        push @filters, (Skynet::Sector::system_name($system_id) //
            (defined($system_id) ? "System $system_id" : $query->{system})) . ' (all sectors)';
    }
    if (defined $query->{sector}) {
        my $sector = Skynet::Sector::id($query->{sector});
        push @filters, defined($sector) ? Skynet::Sector::label($sector) : $query->{sector};
    }
    push @filters, "$query->{ore} >= " . ($query->{minimum} // 0) . '%'
        if defined $query->{ore};
    my $kind = $result->{group_by};
    my $count = @{ $kind ? $result->{groups} : $result->{asteroids} };
    my $range = $count ? 'Showing ' . ($result->{offset} + 1) . '-' . ($result->{offset} + $count)
        : 'No matches';
    $range .= " $kind" . ($count == 1 ? '' : 's') if $kind && $count;
    return join(' | ', 'Public data', @filters, $range);
}

# Format literal group summaries or individual asteroid compositions.
sub rows ($self) {
    return unless $self->{result};
    if ($self->{result}{group_by}) {
        my $ore = $self->{query}{ore};
        return map {
            "$_->{name} | $_->{count} matching asteroid" . ($_->{count} == 1 ? '' : 's')
                . (defined($_->{best_percentage}) ? " | Best $ore $_->{best_percentage}%" : '')
        } @{ $self->{result}{groups} };
    }
    return map {
        my $asteroid = $_;
        my $ores = $asteroid->{ores};
        my @composition = map { "$_ $ores->{$_}%" }
            sort { $ores->{$b} <=> $ores->{$a} || $a cmp $b } keys %$ores;
        Skynet::Sector::label($asteroid->{sector}) . ' | Object ' . $asteroid->{object_id}
            . ' | ' . (@composition ? join(', ', @composition) : 'No recorded ore data');
    } @{ $self->{result}{asteroids} };
}

1;
