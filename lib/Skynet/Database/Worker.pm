package Skynet::Database::Worker;

use v5.36;

# Execute a named database operation and return its response envelope.
sub execute ($class, $request) {
    my $id = $request->{id};
    die "Invalid database request ID\n"
        unless defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]{0,15}\z/;

    my $operation = $request->{operation};
    my $params = $request->{params};
    return { id => $id, ok => 0, error => 'Invalid request' }
        unless defined($operation) && !ref($operation) && ref($params) eq 'HASH';

    # The first operation tests IPC only; SQLite comes in the next milestone.
    if ($operation eq 'system.ping') {
        return { id => $id, ok => 1, result => {
            pid => $$, echo => $params->{echo},
        } };
    }

    return { id => $id, ok => 0, error => 'Unknown operation' };
}

1;
