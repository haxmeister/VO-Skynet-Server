package Skynet::Database::Worker;

use v5.36;
use DBI;

# Open the SQLite database and initialize its small development schema.
sub new ($class, $path) {
    my $dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '', {
        RaiseError => 1, PrintError => 0, AutoCommit => 1,
    });
    $dbh->sqlite_busy_timeout(1000);
    $dbh->do('PRAGMA foreign_keys = ON');

    # Do not adopt or modify an unrelated database by accident.
    my ($version) = $dbh->selectrow_array('PRAGMA user_version');
    my ($application) = $dbh->selectrow_array('PRAGMA application_id');
    if ($version == 0) {
        my ($objects) = $dbh->selectrow_array(
            q{SELECT count(*) FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'}
        );
        die "Database is not an empty Skynet database\n" if $objects || $application;
    }
    elsif ($application != 0x534B594E) { # "SKYN"
        die "Database is not a Skynet database\n";
    }
    elsif ($version != 1) {
        die "Unsupported Skynet database version: $version\n";
    }
    my ($mode) = $dbh->selectrow_array('PRAGMA journal_mode = WAL');
    die "Could not enable SQLite WAL mode\n" unless lc($mode // '') eq 'wal';

    if ($version == 0) {
        $dbh->begin_work;
        $dbh->do(q{
            CREATE TABLE development_counter (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                value INTEGER NOT NULL CHECK (value >= 0)
            )
        });
        $dbh->do('INSERT INTO development_counter (id, value) VALUES (1, 0)');
        $dbh->do('PRAGMA application_id = 0x534B594E');
        $dbh->do('PRAGMA user_version = 1');
        $dbh->commit;
    }
    # Check that the expected row exists before reporting readiness.
    my $self = bless { dbh => $dbh }, $class;
    $self->_counter;
    return $self;
}

# Read the single diagnostic counter from SQLite.
sub _counter ($self) {
    my ($value) = $self->{dbh}->selectrow_array(
        'SELECT value FROM development_counter WHERE id = 1'
    );
    die "Missing development counter\n" unless defined $value;
    return 0 + $value;
}

# Increment the counter in SQLite and return the newly committed value.
sub _increment ($self) {
    my $dbh = $self->{dbh};
    $dbh->begin_work;
    $dbh->do('UPDATE development_counter SET value = value + 1 WHERE id = 1');
    my $value = $self->_counter;
    $dbh->commit;
    return $value;
}

# Execute a named database operation and return its response envelope.
sub execute ($self, $request) {
    my $id = $request->{id};
    die "Invalid database request ID\n"
        unless defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]{0,15}\z/;

    my $operation = $request->{operation};
    my $params = $request->{params};
    return { id => $id, ok => 0, error => 'Invalid request' }
        unless defined($operation) && !ref($operation) && ref($params) eq 'HASH';

    if ($operation eq 'system.ping') {
        return { id => $id, ok => 1, result => {
            pid => $$, echo => $params->{echo},
        } };
    }

    if ($operation eq 'system.counter_read' || $operation eq 'system.counter_increment') {
        my $value = eval {
            $operation eq 'system.counter_read' ? $self->_counter : $self->_increment;
        };
        unless (defined $value) {
            my $error = $@;
            eval { $self->{dbh}->rollback unless $self->{dbh}{AutoCommit} };
            warn "Database counter operation failed: $error";
            return { id => $id, ok => 0, error => 'Database operation failed' };
        }
        return { id => $id, ok => 1, result => { value => $value } };
    }

    return { id => $id, ok => 0, error => 'Unknown operation' };
}

# Disconnect from SQLite after the last request has finished.
sub close ($self) {
    $self->{dbh}->disconnect;
}

1;
