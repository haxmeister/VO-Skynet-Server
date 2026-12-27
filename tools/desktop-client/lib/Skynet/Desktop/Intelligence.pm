package Skynet::Desktop::Intelligence;

use v5.36;
use POSIX qw(strftime);
use Skynet::Sector;

# Keep a live presence snapshot and a small private sighting history.
sub new ($class) {
    return bless { alliance_id => undef, read => 0, receive => 0, pending => 0,
        discard_pending => 0, characters => undef, error => undef, sightings => [] }, $class;
}

# Forget the connection and its pending requests on disconnect.
sub clear ($self) {
    %$self = %{ __PACKAGE__->new };
}

# Apply current membership and grants, dropping data no longer permitted.
sub set_access ($self, $alliance_id, $read, $receive) {
    my $changed = ($self->{alliance_id} // '') ne ($alliance_id // '');
    if ($changed || !$read) {
        @{$self}{qw(characters error)} = (undef, undef);
        $self->{discard_pending} = 1 if $self->{pending};
    }
    $self->{sightings} = [] if $changed || !$receive;
    @{$self}{qw(alliance_id read receive)} = ($alliance_id, $alliance_id && $read, $alliance_id && $receive);
}

# Start one presence request at a time, only for an authorized viewer.
sub begin ($self) {
    return 0 unless $self->{read} && !$self->{pending};
    $self->{pending} = 1;
    $self->{discard_pending} = 0;
    return 1;
}

# Apply the matching snapshot or discard it when identity or permissions changed.
sub finish ($self, $reply) {
    return 0 unless $self->{pending};
    $self->{pending} = 0;
    my $discard = delete $self->{discard_pending};
    return 1 if $discard || !$self->{read};
    if (!$reply->{ok}) {
        $self->{characters} = undef;
        $self->{error} = $reply->{error} // 'Presence request failed';
    }
    elsif (defined($reply->{alliance_id}) && $reply->{alliance_id} eq $self->{alliance_id}
        && ref($reply->{characters}) eq 'ARRAY') {
        $self->{characters} = $reply->{characters};
        $self->{error} = undef;
    }
    else {
        $self->{characters} = undef;
        $self->{error} = 'Membership changed; refresh';
    }
    return 1;
}

# Accept only a sighting addressed to the current authorized alliance.
sub record ($self, $event) {
    return 0 unless $self->{receive} && defined($event->{alliance_id})
        && $event->{alliance_id} eq $self->{alliance_id}
        && defined($event->{name}) && !ref($event->{name})
        && ref($event->{observer}) eq 'HASH' && defined($event->{observer}{name})
        && !ref($event->{observer}{name});
    my $sector = Skynet::Sector::id($event->{sector});
    return 0 unless defined $sector;
    my $timestamp = $event->{reported_at};
    my $when = defined($timestamp) && !ref($timestamp) && $timestamp =~ /\A[0-9]{1,12}\z/
        ? strftime('%H:%M:%S', localtime($timestamp)) . ' | ' : '';
    unshift @{ $self->{sightings} }, $when . $event->{name} . ' | '
        . Skynet::Sector::label($sector) . ' | Seen by ' . $event->{observer}{name};
    pop @{ $self->{sightings} } while @{ $self->{sightings} } > 100;
    return 1;
}

# Show the status of the presence snapshot without inventing offline characters.
sub presence_summary ($self) {
    return 'Join an alliance to view presence.' unless $self->{alliance_id};
    return 'Presence reading permission required.' unless $self->{read};
    return $self->{error} if defined $self->{error};
    return 'Refreshing presence...' if $self->{pending} && !defined $self->{characters};
    return 'Refresh to view online characters.' unless defined $self->{characters};
    my $count = @{ $self->{characters} };
    return $count == 1 ? '1 character online in game' : "$count characters online in game";
}

# Format each online character and its last reported sector for display.
sub presence_rows ($self) {
    return map {
        $_->{name} . ' | ' . (defined($_->{sector}) ? Skynet::Sector::label($_->{sector}) : 'Sector unknown')
    } @{ $self->{characters} // [] };
}

# Explain why the sighting history is empty, or that it is receiving live reports.
sub sighting_summary ($self) {
    return 'Join an alliance to receive sightings.' unless $self->{alliance_id};
    return 'Sighting receive permission required.' unless $self->{receive};
    return @{ $self->{sightings} } ? 'Live sightings (newest first)' : 'No sightings received yet.';
}

# Return the bounded, literal sighting history.
sub sighting_rows ($self) { return @{ $self->{sightings} } }

1;
