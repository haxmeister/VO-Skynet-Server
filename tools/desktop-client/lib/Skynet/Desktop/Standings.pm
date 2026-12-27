package Skynet::Desktop::Standings;

use v5.36;
use utf8;

# Keep an alliance-scoped, revisioned cache independent of the GUI.
sub new ($class) {
    return bless { rows => {}, read => 0, write => 0, pending => 0, ready => 0 }, $class;
}

# Match names the same way SQLite NOCASE does (ASCII case folding).
sub key ($name) { $name =~ tr/A-Z/a-z/; return $name }

# Forget every record and outstanding request on disconnect.
sub clear ($self) { %$self = %{ __PACKAGE__->new } }

# Discard the cache and any in-flight reply; the next request starts at the first page.
sub restart ($self) {
    $self->{rows} = {};
    @{$self}{qw(ready revision after error)} = (0, undef, undef, undef);
    $self->{discard} = 1 if $self->{pending};
}

# Clear standing data when membership or either permission changes.
sub set_access ($self, $id, $read, $write) {
    $read = $id && $read ? 1 : 0;
    $write = $id && $write ? 1 : 0;
    my $changed = ($self->{alliance_id} // '') ne ($id // '')
        || $read != $self->{read} || $write != $self->{write};
    $self->restart if $changed;
    @{$self}{qw(alliance_id read write)} = ($id, $read, $write);
    return $changed;
}

# Return whether cached standing reads or edits are permitted.
sub can_read ($self) { return $self->{read} }

# Return whether the selected character is allowed to assign standings.
sub can_write ($self) { return $self->{write} }

# Return one continuation request, or no request while ready, pending or in error.
sub begin ($self) {
    return unless $self->{read} && !$self->{pending} && !$self->{ready} && !$self->{error};
    $self->{pending} = 1;
    return defined($self->{after}) ? { after => $self->{after}, revision => $self->{revision} } : {};
}

# Validate a row's shape before adding it to the local cache.
sub _valid_record ($row) {
    return ref($row) eq 'HASH' && defined($row->{name}) && !ref($row->{name})
        && defined($row->{standing}) && !ref($row->{standing}) && $row->{standing} =~ /\A(?:ally|neutral|kos)\z/
        && defined($row->{note}) && !ref($row->{note});
}

# Consume one revision-consistent page; show records only once the full cache is ready.
sub finish ($self, $reply) {
    return 0 unless $self->{pending};
    $self->{pending} = 0;
    my $discard = delete $self->{discard};
    return 1 if $discard || !$self->{read};
    unless ($reply->{ok}) {
        $self->restart;
        $self->{error} = $reply->{error} // 'Standing list failed'
            unless ($reply->{error} // '') eq 'Standings changed; restart list';
        return 1;
    }
    unless (defined($reply->{alliance_id}) && $reply->{alliance_id} eq $self->{alliance_id}
        && defined($reply->{revision}) && !ref($reply->{revision}) && $reply->{revision} =~ /\A[0-9]+\z/
        && (!defined($self->{revision}) || $reply->{revision} == $self->{revision})
        && ref($reply->{records}) eq 'ARRAY' && !grep { !_valid_record($_) } @{$reply->{records}}) {
        $self->restart;
        $self->{error} = 'Invalid standing page; refresh';
        return 1;
    }
    $self->{revision} = $reply->{revision};
    $self->{rows}{key($_->{name})} = $_ for @{$reply->{records}};
    $self->{after} = $reply->{next_after};
    $self->{ready} = !defined($self->{after});
    return 1;
}

# Apply a consecutive update or drop the incomplete/outdated cache so it can reload.
sub changed ($self, $event) {
    return 0 unless $self->{read} && defined($event->{alliance_id})
        && $event->{alliance_id} eq $self->{alliance_id};
    return 0 unless defined($event->{revision}) && !ref($event->{revision})
        && $event->{revision} =~ /\A[0-9]+\z/;
    return 0 if defined($self->{revision}) && $event->{revision} <= $self->{revision};
    unless ($self->{ready} && $event->{revision} == $self->{revision} + 1
        && defined($event->{name}) && !ref($event->{name})
        && (!defined($event->{record}) || _valid_record($event->{record}))) {
        $self->restart;
        return 1;
    }
    my $name = key($event->{name});
    if (defined($event->{record})) { $self->{rows}{$name} = $event->{record} }
    else { delete $self->{rows}{$name} }
    $self->{revision} = $event->{revision};
    return 1;
}

# Look up a target locally; undef is unknown or the cache is not ready.
sub lookup ($self, $name) {
    return unless $self->{ready} && $self->{read};
    return $self->{rows}{key($name)};
}

# Return sorted matching records for the view; no partial or unauthorized data.
sub matches ($self, $query = '') {
    return () unless $self->{ready} && $self->{read};
    $query = key($query);
    return map { $self->{rows}{$_} }
        grep { index($_, $query) >= 0 } sort keys %{$self->{rows}};
}

# Summarize cache state and any query results, limiting displayed rows only.
sub summary ($self, $query = '') {
    return 'Join an alliance to view standings.' unless $self->{alliance_id};
    return 'Standing reading permission required.' unless $self->{read};
    return $self->{error} if $self->{error};
    return 'Loading standings...' unless $self->{ready};
    my $count = scalar $self->matches($query);
    return 'No matching standings.' unless $count;
    return "$count matching standing(s)" . ($count > 100 ? ' — showing first 100; narrow search' : '');
}

# Format at most 100 matching records as literal text for RmlUi.
sub rows ($self, $query = '') {
    my @rows = $self->matches($query);
    splice @rows, 100 if @rows > 100;
    return map { $_->{name} . ' | ' . uc($_->{standing}) . (length($_->{note}) ? ' | ' . $_->{note} : '') } @rows;
}

1;
