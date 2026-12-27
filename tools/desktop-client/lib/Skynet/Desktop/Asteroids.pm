package Skynet::Desktop::Asteroids;

use v5.36;
use Skynet::Sector;

# Keep search and summary results and the exact filters that produced them.
sub new ($class) {
    return bless { pending => undef, query => undef, result => undef, pending_action => undef, discard_pending => 0 }, $class;
}

# Forget all results and requests when disconnecting from a server.
sub clear ($self) {
    @{$self}{qw(pending query result pending_action discard_pending)} = (undef, undef, undef, undef, 0);
}

# Drop private displayed data on an identity or membership change.
# Keep the pending request slot until its reply arrives so replies cannot be mixed.
sub clear_private ($self) {
    if ($self->{result} && ($self->{result}{scope} // '') eq 'visible') {
        @{$self}{qw(query result)} = (undef, undef);
    }
    $self->{discard_pending} = 1 if $self->{pending} && ($self->{pending}{scope} // '') eq 'visible';
}

# Record the filters for a new or paged search; allow only one request at a time.
sub begin ($self, $query, $action = 'asteroid.search') {
    return 0 if $self->{pending};
    $self->{pending} = { %$query };
    $self->{pending_action} = $action;
    $self->{discard_pending} = 0;
    return 1;
}

# Apply the matching reply; preserve the old page if the search failed.
sub finish ($self, $reply) {
    return 0 if !$self->{pending} || (defined($reply->{action})
        && $reply->{action} ne $self->{pending_action} . '_result');
    my $query = delete $self->{pending};
    delete $self->{pending_action};
    my $discard = delete $self->{discard_pending};
    if ($reply->{ok} && !$discard) {
        $self->{query} = $query;
        $self->{result} = $reply;
    }
    return 1;
}

# Return the next or previous page using the original search filters.
sub page ($self, $direction) {
    return if $self->{pending} || !$self->{result} || $self->{result}{location};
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
    my $visibility = ($result->{scope} // 'public') eq 'visible' ? 'Public + alliance data' : 'Public data';
    if ($result->{location}) {
        return join(' | ', $visibility, $result->{location}{name},
            "$result->{asteroid_count} known asteroids",
            "$result->{asteroids_with_ore} with ore data",
            "$result->{sector_count} recorded sectors");
    }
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
    return join(' | ', $visibility, @filters, $range);
}

# Format ore summaries, location groups, or individual asteroid compositions.
sub rows ($self) {
    return unless $self->{result};
    if ($self->{result}{location}) {
        my $ores = $self->{result}{ores};
        return map {
            my $stats = $ores->{$_};
            "$_ | $stats->{count} asteroid" . ($stats->{count} == 1 ? '' : 's') . " | Best $stats->{max_percentage}%"
                . " | Avg $stats->{average_percentage}% | Min $stats->{min_percentage}%"
        } sort { $ores->{$b}{count} <=> $ores->{$a}{count} || $a cmp $b } keys %$ores;
    }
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
