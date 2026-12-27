package Skynet::Desktop::Standings;

use v5.36;
use utf8;
use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
use Skynet::Protocol;

# Keep an alliance-scoped, revisioned cache independent of the GUI.
sub new ($class) {
    return bless { rows => {}, read => 0, write => 0, warranty_write => 0, pending => 0, ready => 0 }, $class;
}

# Match names the same way SQLite NOCASE does (ASCII case folding).
sub key ($name) { $name =~ tr/A-Z/a-z/; return $name }

# Forget every record and outstanding request on disconnect.
sub clear ($self) { %$self = %{ __PACKAGE__->new } }

# Discard the cache and any in-flight reply; the next request starts at the first page.
sub restart ($self) {
    $self->{rows} = {};
    @{$self}{qw(ready revision after error server_time clock_anchor)} = (0, undef, undef, undef, undef, undef);
    $self->{discard} = 1 if $self->{pending};
}

# Clear standing data when membership or any permission changes.
sub set_access ($self, $id, $read, $write, $warranty_write = 0) {
    $read = $id && $read ? 1 : 0;
    $write = $id && $write ? 1 : 0;
    $warranty_write = $id && $warranty_write ? 1 : 0;
    my $changed = ($self->{alliance_id} // '') ne ($id // '')
        || $read != $self->{read} || $write != $self->{write} || $warranty_write != $self->{warranty_write};
    $self->restart if $changed;
    @{$self}{qw(alliance_id read write warranty_write)} = ($id, $read, $write, $warranty_write);
    return $changed;
}

# Return whether cached standing reads or edits are permitted.
sub can_read ($self) { return $self->{read} }

# Return whether the selected character is allowed to assign standings.
sub can_write ($self) { return $self->{write} }

# Return whether the selected character can grant or revoke warranties.
sub can_warranty_write ($self) { return $self->{warranty_write} }

# Convert a user-entered duration to explicit seconds, accepting d/h/m/s or bare seconds.
sub duration_seconds ($value) {
    return unless defined($value) && !ref($value);
    $value =~ s/\A\s+|\s+\z//g;
    return unless $value =~ /\A([1-9][0-9]{0,8})([dhms]?)\z/i;
    my ($amount, $unit) = ($1, lc $2);
    my %seconds = (d => 86400, h => 3600, m => 60, s => 1, '' => 1);
    my $duration = $amount * $seconds{$unit};
    return $duration <= Skynet::Protocol::MAX_WARRANTY_SECONDS ? $duration : undef;
}

# Estimate server time using a server timestamp and local monotonic elapsed time.
sub _update_clock ($self, $timestamp) {
    return unless defined($timestamp) && !ref($timestamp) && $timestamp =~ /\A[1-9][0-9]{0,11}\z/;
    @{$self}{qw(server_time clock_anchor)} = (0 + $timestamp, clock_gettime(CLOCK_MONOTONIC));
}

# Return the estimated current server Unix time (local wall time for an older server).
sub server_now ($self) {
    return time unless defined $self->{server_time};
    return $self->{server_time} + int(clock_gettime(CLOCK_MONOTONIC) - $self->{clock_anchor});
}

# Return one continuation request, or no request while ready, pending or in error.
sub begin ($self) {
    return unless $self->{read} && !$self->{pending} && !$self->{ready} && !$self->{error};
    $self->{pending} = 1;
    return defined($self->{after}) ? { after => $self->{after}, revision => $self->{revision} } : {};
}

# Validate a row's shape before adding it to the local cache.
sub _valid_record ($row) {
    return 0 unless ref($row) eq 'HASH' && defined($row->{name}) && !ref($row->{name})
        && exists($row->{standing}) && defined($row->{note}) && !ref($row->{note});
    return 0 if defined($row->{standing}) && (ref($row->{standing}) || $row->{standing} !~ /\A(?:ally|neutral|kos)\z/);
    return 0 if defined($row->{warranty_expires_at}) && (ref($row->{warranty_expires_at})
        || $row->{warranty_expires_at} !~ /\A[1-9][0-9]{0,14}\z/);
    return defined($row->{standing}) || defined($row->{warranty_expires_at});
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
    $self->_update_clock($reply->{server_time});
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
    $self->_update_clock($event->{server_time});
    $self->{revision} = $event->{revision};
    return 1;
}

# Look up a target locally; undef is unknown or the cache is not ready.
sub lookup ($self, $name) {
    return unless $self->{ready} && $self->{read};
    return $self->{rows}{key($name)};
}

# Return the underlying status unless an active warranty takes precedence.
sub _effective ($record, $now) {
    return 'unknown' unless $record;
    return 'protected' if defined($record->{warranty_expires_at}) && $record->{warranty_expires_at} > $now;
    return $record->{standing} // 'unknown';
}

# Look up a target's effective standing without a server request.
sub effective_status ($self, $name, $now = $self->server_now) {
    return _effective(scalar($self->lookup($name)), $now);
}

# Return remaining seconds, zero for expired, or undef for no warranty or unavailable data.
sub warranty_remaining ($self, $name, $now = $self->server_now) {
    my $record = $self->lookup($name) or return;
    return unless defined $record->{warranty_expires_at};
    my $remaining = $record->{warranty_expires_at} - $now;
    return $remaining > 0 ? $remaining : 0;
}

# Format remaining seconds with compact, explicit units.
sub _duration_label ($seconds) {
    my @parts;
    for my $unit ([86400, 'd'], [3600, 'h'], [60, 'm'], [1, 's']) {
        my ($length, $suffix) = @$unit;
        my $count = int($seconds / $length);
        push @parts, "$count$suffix" if $count;
        $seconds %= $length;
    }
    return @parts ? join(' ', @parts) : '0s';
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
sub rows ($self, $query = '', $now = $self->server_now) {
    my @rows = $self->matches($query);
    splice @rows, 100 if @rows > 100;
    return map {
        my $record = $_;
        my $base = uc($record->{standing} // 'unknown');
        my $status = uc(_effective($record, $now));
        if ($status eq 'PROTECTED') {
            $status .= ' (' . _duration_label($record->{warranty_expires_at} - $now)
                . ' remaining) | Base: ' . $base;
        }
        elsif (defined $record->{warranty_expires_at}) {
            $status .= ' | Warranty expired';
        }
        $record->{name} . ' | ' . $status . (length($record->{note}) ? ' | ' . $record->{note} : '')
    } @rows;
}

1;
