package Skynet::Desktop::Chat;

use v5.36;

# Keep a small, entirely local live-message history.
sub new ($class) { return bless { messages => [] }, $class }

# Discard chat history when the account or selected character changes.
sub clear ($self) { $self->{messages} = [] }

# Record only server chat events, with alliance IDs kept separate from public chat.
sub record ($self, $message) {
    my ($channel, $sender, $text) = @$message{qw(channel sender text)};
    return 0 unless defined($channel) && !ref($channel) && $channel =~ /\A(?:public|alliance)\z/
        && ref($sender) eq 'HASH' && defined($sender->{name}) && !ref($sender->{name})
        && defined($text) && !ref($text);
    my $id = $message->{alliance_id};
    return 0 if $channel eq 'alliance' && (!defined($id) || ref($id));
    push @{ $self->{messages} }, {
        channel => $channel, alliance_id => $id, line => $sender->{name} . ': ' . $text,
    };
    shift @{ $self->{messages} } while @{ $self->{messages} } > 100;
    return 1;
}

# Drop private history belonging to a previous alliance.
sub retain_alliance ($self, $id) {
    $self->{messages} = [grep {
        $_->{channel} eq 'public' || (defined($id) && $_->{alliance_id} eq $id)
    } @{ $self->{messages} }];
}

# Return literal text rows for the chosen channel and confirmed alliance only.
sub rows ($self, $channel, $id = undef) {
    return map { $_->{line} } grep {
        $_->{channel} eq $channel
            && ($channel eq 'public' || (defined($id) && $_->{alliance_id} eq $id))
    } @{ $self->{messages} };
}

1;
