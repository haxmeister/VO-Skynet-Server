package Skynet::RPC;

use v5.36;
use Scalar::Util qw(blessed);

# Register the trusted RPC category objects supplied at server startup.
sub new ($class, %handlers) {
    for my $category (keys %handlers) {
        die "Invalid RPC category\n"
            unless $category =~ /\A[a-z][a-z0-9_]{0,31}\z/
                && blessed($handlers{$category});
    }
    return bless { handlers => \%handlers }, $class;
}

# Resolve a category and invoke only its explicitly prefixed RPC method.
sub dispatch ($self, $client, $message) {
    return unless ref($message) eq 'HASH';

    my $action = $message->{action};
    return unless defined($action) && !ref($action);

    my ($category, $method) =
        $action =~ /\A([a-z][a-z0-9_]{0,31})\.([a-z][a-z0-9_]{0,63})\z/;
    return unless defined $method;

    my $rpc = $self->{handlers}{$category} or return;
    my $handler = $rpc->can("rpc_$method") or return;

    return $handler->($rpc, $client, $message);
}

1;
