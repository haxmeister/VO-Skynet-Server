package Skynet::Database::Asteroid;

use v5.36;
use DBI;
use DBD::SQLite::Constants qw(SQLITE_OPEN_READONLY);
use Skynet::Protocol;

use constant PAGE_SIZE => 50;
my @ores = Skynet::Protocol::ore_types();
my %ore = map { $_ => 1 } @ores;

# Create separate tables for the public historical Flyboy records.
sub create_schema ($class, $dbh) {
    $dbh->do(q{
        CREATE TABLE flyboy_asteroids (
            sector INTEGER NOT NULL CHECK (sector > 0),
            object_id INTEGER NOT NULL CHECK (object_id > 0),
            PRIMARY KEY (sector, object_id)
        ) WITHOUT ROWID
    });
    $dbh->do(q{
        CREATE TABLE flyboy_ores (
            sector INTEGER NOT NULL,
            object_id INTEGER NOT NULL,
            ore TEXT NOT NULL,
            percentage REAL NOT NULL CHECK (percentage BETWEEN 0 AND 100),
            PRIMARY KEY (sector, object_id, ore),
            FOREIGN KEY (sector, object_id)
                REFERENCES flyboy_asteroids (sector, object_id)
        ) WITHOUT ROWID
    });
    $dbh->do(q{
        CREATE INDEX flyboy_ore_search
        ON flyboy_ores (ore, percentage DESC, sector, object_id)
    });
}

# Keep the worker's existing database handle for asteroid operations.
sub new ($class, $dbh) {
    return bless { dbh => $dbh }, $class;
}

# Check the numeric IDs used by the original Flyboy backup.
sub _valid_id ($value) {
    return defined($value) && !ref($value)
        && $value =~ /\A[1-9][0-9]{0,9}\z/ && $value <= 2147483647;
}

# Check a recorded or requested percentage without treating NULL as zero.
sub _valid_percentage ($value) {
    return defined($value) && !ref($value)
        && $value =~ /\A[0-9]{1,3}(?:\.[0-9]{1,15})?\z/ && $value <= 100;
}

# Import a verified staging database once, in a single transaction.
# The source is opened read-only; an invalid row rolls back the whole import.
sub import_flyboy ($self, $path) {
    die "Invalid Flyboy staging file path\n"
        if !defined($path) || ref($path) || $path =~ /[;\0]/ || $path =~ /\Afile:/
            || !-f $path;
    my $source = DBI->connect("dbi:SQLite:dbname=$path", '', '', {
        RaiseError => 1, PrintError => 0, AutoCommit => 1,
        sqlite_open_flags => SQLITE_OPEN_READONLY,
    });
    my $dbh = $self->{dbh};
    my ($rows, $percentages) = (0, 0);
    my $ok = eval {
        my @expected = ('sector', 'objectId', @ores);
        my $columns = $source->selectcol_arrayref('PRAGMA table_info(roids)', { Columns => [2] });
        die "Not a Flyboy staging database\n"
            unless join(',', @$columns) eq join(',', @expected);
        $source->begin_work;
        my ($integrity) = $source->selectrow_array('PRAGMA integrity_check');
        die "Flyboy staging integrity check failed\n" unless $integrity eq 'ok';
        $dbh->begin_work;
        # Take the write lock before checking whether an import already exists.
        $dbh->do('UPDATE flyboy_asteroids SET sector = sector WHERE 0');
        die "Flyboy data already imported\n"
            if $dbh->selectrow_array('SELECT EXISTS(SELECT 1 FROM flyboy_asteroids)');
        my $read = $source->prepare('SELECT * FROM roids');
        $read->execute;
        my $asteroid = $dbh->prepare('INSERT INTO flyboy_asteroids VALUES (?, ?)');
        my $ore = $dbh->prepare('INSERT INTO flyboy_ores VALUES (?, ?, ?, ?)');
        while (my $row = $read->fetchrow_arrayref) {
            my ($sector, $object, @values) = @$row;
            die "Invalid Flyboy asteroid key\n"
                unless _valid_id($sector) && _valid_id($object);
            $asteroid->execute($sector, $object);
            ++$rows;
            for my $i (0 .. $#ores) {
                next unless defined $values[$i];
                die "Invalid Flyboy ore percentage\n" unless _valid_percentage($values[$i]);
                $ore->execute($sector, $object, $ores[$i], 0 + $values[$i]);
                ++$percentages;
            }
        }
        die "Flyboy staging database is empty\n" unless $rows;
        $source->commit;
        $dbh->commit;
        1;
    };
    my $error = $@;
    unless ($ok) {
        eval { $dbh->rollback unless $dbh->{AutoCommit} };
        eval { $source->rollback unless $source->{AutoCommit} };
    }
    $source->disconnect;
    die $error unless $ok;
    return { asteroids => $rows, percentages => $percentages };
}

# Validate a public search and return one bounded page with recorded ore composition.
sub search ($self, $params) {
    my ($sector, $name, $minimum, $offset) = @{$params}{qw(sector ore minimum offset)};
    return { ok => 0, error => 'Sector must be a positive integer' }
        if exists($params->{sector}) && !_valid_id($sector);
    return { ok => 0, error => 'Choose a known ore type' }
        if exists($params->{ore}) && (!defined($name) || ref($name) || !$ore{$name});
    return { ok => 0, error => 'Enter a sector or choose an ore type' }
        unless defined($sector) || defined($name);
    return { ok => 0, error => 'Minimum percentage requires an ore type and must be 0 to 100' }
        if exists($params->{minimum}) && (!defined($name) || !_valid_percentage($minimum));
    $minimum //= 0;
    return { ok => 0, error => 'Invalid search offset' }
        if exists($params->{offset}) && (!defined($offset) || ref($offset)
            || $offset !~ /\A(?:0|[1-9][0-9]{0,8})\z/);
    $offset //= 0;

    my (@where, @bind, $sql, $order);
    if (defined $name) {
        $sql = 'SELECT sector, object_id FROM flyboy_ores';
        push @where, 'ore = ?', 'percentage >= ?';
        push @bind, $name, 0 + $minimum;
        $order = 'percentage DESC, sector, object_id';
    }
    else {
        $sql = 'SELECT sector, object_id FROM flyboy_asteroids';
        $order = 'sector, object_id';
    }
    if (defined $sector) {
        push @where, 'sector = ?';
        push @bind, 0 + $sector;
    }
    $sql .= ' WHERE ' . join(' AND ', @where)
        . " ORDER BY $order LIMIT ? OFFSET ?";
    my $dbh = $self->{dbh};
    my $matches = $dbh->selectall_arrayref($sql, { Slice => {} }, @bind, PAGE_SIZE + 1, 0 + $offset);
    my $more = @$matches > PAGE_SIZE;
    pop @$matches if $more;
    my $composition = $dbh->prepare(
        'SELECT ore, percentage FROM flyboy_ores WHERE sector = ? AND object_id = ?'
    );
    for my $match (@$matches) {
        $composition->execute($match->{sector}, $match->{object_id});
        my %values;
        while (my ($ore, $percentage) = $composition->fetchrow_array) {
            $values{$ore} = 0 + $percentage;
        }
        $match->{sector} = 0 + $match->{sector};
        $match->{object_id} = 0 + $match->{object_id};
        $match->{ores} = \%values;
    }
    return { ok => 1, result => {
        asteroids => $matches, offset => 0 + $offset,
        next_offset => $more ? $offset + PAGE_SIZE : undef, source => 'Flyboy (ITO)',
    } };
}

1;
