package Skynet::Database::Asteroid;

use v5.36;
use DBI;
use DBD::SQLite::Constants qw(SQLITE_OPEN_READONLY);
use Skynet::Protocol;
use Skynet::Sector;

use constant PAGE_SIZE => 50;
my @ores = Skynet::Protocol::ore_types();
my %ore = map { $_ => 1 } @ores;

# Store every asteroid in the same schema, public or owned by an alliance.
sub create_schema ($class, $dbh) {
    $dbh->do(q{
        CREATE TABLE asteroids (
            id INTEGER PRIMARY KEY,
            sector INTEGER NOT NULL CHECK (sector > 0),
            object_id INTEGER NOT NULL CHECK (object_id > 0),
            alliance_id INTEGER REFERENCES alliances (id)
        )
    });
    # NULL means public. Each alliance has its own independent discoveries.
    $dbh->do(q{
        CREATE UNIQUE INDEX asteroid_public_key ON asteroids (sector, object_id)
        WHERE alliance_id IS NULL
    });
    $dbh->do(q{
        CREATE UNIQUE INDEX asteroid_alliance_key ON asteroids (alliance_id, sector, object_id)
        WHERE alliance_id IS NOT NULL
    });
    $dbh->do(q{
        CREATE TABLE asteroid_ores (
            asteroid_id INTEGER NOT NULL REFERENCES asteroids (id) ON DELETE CASCADE,
            ore TEXT NOT NULL,
            percentage REAL NOT NULL CHECK (percentage BETWEEN 0 AND 100),
            PRIMARY KEY (asteroid_id, ore)
        ) WITHOUT ROWID
    });
    $dbh->do(q{
        CREATE INDEX asteroid_ore_search
        ON asteroid_ores (ore, percentage DESC, asteroid_id)
    });
}

# Move a version 5 database's Flyboy records into the ordinary public records.
# The worker runs this whole migration inside one transaction.
sub migrate_v5 ($class, $dbh) {
    $class->create_schema($dbh);
    $dbh->do(q{
        INSERT INTO asteroids (sector, object_id)
        SELECT sector, object_id FROM flyboy_asteroids
    });
    $dbh->do(q{
        INSERT INTO asteroid_ores (asteroid_id, ore, percentage)
        SELECT a.id, f.ore, f.percentage
        FROM flyboy_ores AS f
        JOIN asteroids AS a
            ON a.sector = f.sector AND a.object_id = f.object_id
            AND a.alliance_id IS NULL
    });
    die "Asteroid migration count mismatch\n"
        unless $dbh->selectrow_array('SELECT count(*) FROM asteroids')
            == $dbh->selectrow_array('SELECT count(*) FROM flyboy_asteroids')
        && $dbh->selectrow_array('SELECT count(*) FROM asteroid_ores')
            == $dbh->selectrow_array('SELECT count(*) FROM flyboy_ores');
    $dbh->do('DROP TABLE flyboy_ores');
    $dbh->do('DROP TABLE flyboy_asteroids');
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

# Seed an empty public database with the staging records in one transaction.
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
        $dbh->do('UPDATE asteroids SET sector = sector WHERE 0');
        die "Public asteroid data already exists; refusing to overwrite it\n"
            if $dbh->selectrow_array('SELECT EXISTS(SELECT 1 FROM asteroids WHERE alliance_id IS NULL)');
        my $read = $source->prepare('SELECT * FROM roids');
        $read->execute;
        my $asteroid = $dbh->prepare('INSERT INTO asteroids (sector, object_id) VALUES (?, ?)');
        my $ore = $dbh->prepare('INSERT INTO asteroid_ores (asteroid_id, ore, percentage) VALUES (?, ?, ?)');
        while (my $row = $read->fetchrow_arrayref) {
            my ($sector, $object, @values) = @$row;
            die "Invalid Flyboy asteroid key\n"
                unless _valid_id($sector) && _valid_id($object);
            $asteroid->execute($sector, $object);
            my $id = $dbh->sqlite_last_insert_rowid;
            ++$rows;
            for my $i (0 .. $#ores) {
                next unless defined $values[$i];
                die "Invalid Flyboy ore percentage\n" unless _valid_percentage($values[$i]);
                $ore->execute($id, $ores[$i], 0 + $values[$i]);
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

# Group the complete matching set by system or sector before applying the page limit.
# The FROM and WHERE clauses are built by search() from fixed SQL and bound values.
sub _group_search ($self, $group_by, $from, $where, $bind, $has_ore, $offset) {
    my $key = $group_by eq 'system'
        ? '(a.sector - 1) / ' . Skynet::Sector::SECTORS_PER_SYSTEM() . ' + 1'
        : 'a.sector';
    my $select = "SELECT $key AS group_id, count(*) AS count";
    $select .= ', max(o.percentage) AS best_percentage' if $has_ore;
    my $order = $has_ore ? 'best_percentage DESC, count DESC, group_id' : 'count DESC, group_id';
    my $sql = "$select $from WHERE " . join(' AND ', @$where)
        . " GROUP BY group_id ORDER BY $order LIMIT ? OFFSET ?";
    my $groups = $self->{dbh}->selectall_arrayref($sql, { Slice => {} },
        @$bind, PAGE_SIZE + 1, 0 + $offset);
    my $more = @$groups > PAGE_SIZE;
    pop @$groups if $more;
    for my $group (@$groups) {
        my $id = 0 + delete($group->{group_id});
        $group->{count} = 0 + $group->{count};
        $group->{best_percentage} = 0 + $group->{best_percentage} if $has_ore;
        if ($group_by eq 'system') {
            $group->{system_id} = $id;
            $group->{name} = Skynet::Sector::system_name($id) // "System $id";
        }
        else {
            $group->{sector} = $id;
            $group->{name} = Skynet::Sector::label($id);
        }
    }
    return { ok => 1, result => {
        group_by => $group_by, groups => $groups, offset => 0 + $offset,
        next_offset => $more ? $offset + PAGE_SIZE : undef, scope => 'public',
    } };
}

# Validate a public search and return a page of individual asteroids or location summaries.
sub search ($self, $params) {
    my ($sector, $system, $name, $minimum, $offset, $group_by) =
        @{$params}{qw(sector system ore minimum offset group_by)};
    return { ok => 0, error => 'Group by system, sector or asteroid' }
        if exists($params->{group_by}) && (!defined($group_by) || ref($group_by)
            || $group_by !~ /\A(?:system|sector|asteroid)\z/);
    $group_by //= 'asteroid';
    return { ok => 0, error => 'Choose either a system or a sector, not both' }
        if exists($params->{sector}) && exists($params->{system});
    my $range;
    if (exists $params->{system}) {
        $range = Skynet::Sector::system_range($system);
        return { ok => 0, error => 'Enter a system name such as Odia or a numeric system ID' } unless $range;
    }
    if (exists $params->{sector}) {
        $sector = Skynet::Sector::id($sector);
        return { ok => 0, error => 'Enter a sector ID or a location such as Odia M-14' }
            unless defined $sector;
    }
    return { ok => 0, error => 'Choose a known ore type' }
        if exists($params->{ore}) && (!defined($name) || ref($name) || !$ore{$name});
    return { ok => 0, error => 'Enter a system or sector, or choose an ore type' }
        unless defined($sector) || $range || defined($name) || $group_by ne 'asteroid';
    return { ok => 0, error => 'Minimum percentage requires an ore type and must be 0 to 100' }
        if exists($params->{minimum}) && (!defined($name) || !_valid_percentage($minimum));
    $minimum //= 0;
    return { ok => 0, error => 'Invalid search offset' }
        if exists($params->{offset}) && (!defined($offset) || ref($offset)
            || $offset !~ /\A(?:0|[1-9][0-9]{0,8})\z/);
    $offset //= 0;

    my @where = ('a.alliance_id IS NULL');
    my (@bind, $from, $order);
    if (defined $name) {
        $from = 'FROM asteroid_ores AS o JOIN asteroids AS a ON a.id = o.asteroid_id';
        push @where, 'o.ore = ?', 'o.percentage >= ?';
        push @bind, $name, 0 + $minimum;
        $order = 'o.percentage DESC, a.sector, a.object_id';
    }
    else {
        $from = 'FROM asteroids AS a';
        $order = 'a.sector, a.object_id';
    }
    if (defined $sector) {
        push @where, 'a.sector = ?';
        push @bind, 0 + $sector;
    }
    if ($range) {
        push @where, 'a.sector BETWEEN ? AND ?';
        push @bind, @$range;
    }
    # Apply the same authorization and filters whether grouping or listing individual rocks.
    return $self->_group_search($group_by, $from, \@where, \@bind, defined($name), $offset)
        if $group_by ne 'asteroid';
    my $sql = "SELECT a.id, a.sector, a.object_id $from WHERE " . join(' AND ', @where)
        . " ORDER BY $order LIMIT ? OFFSET ?";
    my $dbh = $self->{dbh};
    my $matches = $dbh->selectall_arrayref($sql, { Slice => {} }, @bind, PAGE_SIZE + 1, 0 + $offset);
    my $more = @$matches > PAGE_SIZE;
    pop @$matches if $more;
    my $composition = $dbh->prepare(
        'SELECT ore, percentage FROM asteroid_ores WHERE asteroid_id = ?'
    );
    for my $match (@$matches) {
        $composition->execute(delete $match->{id});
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
        next_offset => $more ? $offset + PAGE_SIZE : undef, scope => 'public',
    } };
}

1;
