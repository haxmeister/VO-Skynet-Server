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
sub new ($class, $dbh, $alliances) {
    return bless { dbh => $dbh, alliances => $alliances }, $class;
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

# Validate a complete scan and store its composition in one transaction.
sub scan ($self, $params) {
    my ($sector, $object, $values) = @$params{qw(sector object_id ores)};
    return { ok => 0, error => 'Scan requires positive numeric sector and object IDs' }
        unless _valid_id($sector) && _valid_id($object);
    return { ok => 0, error => 'Scan requires recorded ore percentages' }
        unless ref($values) eq 'HASH' && keys %$values;
    for my $name (keys %$values) {
        return { ok => 0, error => 'Invalid ore name or percentage' }
            unless $ore{$name} && _valid_percentage($values->{$name});
    }
    return { ok => 0, error => 'Scan requires at least one positive ore percentage' }
        unless grep { $_ > 0 } values %$values;

    my $dbh = $self->{dbh};
    $dbh->begin_work;
    my $reply = $self->_store_scan($params, 0 + $sector, 0 + $object, $values);
    $reply->{ok} ? $dbh->commit : $dbh->rollback;
    return $reply;
}

# Resolve storage from trusted membership and replace the previous ore rows atomically.
sub _store_scan ($self, $params, $sector, $object, $values) {
    my $membership = $self->{alliances}->membership($params, 'asteroid_write')
        or return { ok => 0, error => 'Character not found' };
    my $alliance = $membership->{alliance_id};
    # Do not turn a scan into public data after an intervening membership change.
    my $expected = $params->{expected_alliance_id};
    return { ok => 0, error => 'Alliance membership changed; retry' }
        unless exists($params->{expected_alliance_id})
            && (!defined($alliance) && !defined($expected)
                || defined($alliance) && defined($expected) && $alliance == $expected);

    my $dbh = $self->{dbh};
    my ($id) = $dbh->selectrow_array(q{
        SELECT id FROM asteroids WHERE sector = ? AND object_id = ? AND alliance_id IS NULL
    }, undef, $sector, $object);
    my $owner;
    # A public record always wins; a private record can only be changed by its own alliance.
    if (!defined($id) && defined($alliance)) {
        return { ok => 0, error => 'Alliance asteroid write permission required' }
            unless $membership->{allowed};
        $owner = $alliance;
        ($id) = $dbh->selectrow_array(q{
            SELECT id FROM asteroids WHERE sector = ? AND object_id = ? AND alliance_id = ?
        }, undef, $sector, $object, $owner);
    }
    if (!defined $id) {
        $dbh->do('INSERT INTO asteroids (sector, object_id, alliance_id) VALUES (?, ?, ?)',
            undef, $sector, $object, $owner);
        $id = $dbh->sqlite_last_insert_rowid;
    }

    $dbh->do('DELETE FROM asteroid_ores WHERE asteroid_id = ?', undef, $id);
    my $insert = $dbh->prepare('INSERT INTO asteroid_ores (asteroid_id, ore, percentage) VALUES (?, ?, ?)');
    $insert->execute($id, $_, 0 + $values->{$_}) for sort keys %$values;
    return { ok => 1, result => {
        sector => $sector, object_id => $object,
        scope => defined($owner) ? 'alliance' : 'public',
        (defined($owner) ? (alliance_id => 0 + $owner) : ()),
    } };
}

# Resolve visible records using current worker-side membership and read permission.
# Public records take precedence over any private record of the same asteroid.
sub _visibility ($self, $params) {
    my $scope = 'public';
    if (exists $params->{scope}) {
        $scope = $params->{scope};
        return { error => 'Scope must be public or visible' }
            unless defined($scope) && !ref($scope) && $scope =~ /\A(?:public|visible)\z/;
    }
    my $id = $scope eq 'visible'
        ? $self->{alliances}->authorized_alliance($params, 'asteroid_read') : undef;
    return { where => 'a.alliance_id IS NULL', bind => [], result => { scope => 'public' } }
        unless defined $id;
    return {
        where => q{(a.alliance_id IS NULL OR (a.alliance_id = ? AND NOT EXISTS (
            SELECT 1 FROM asteroids p
            WHERE p.alliance_id IS NULL AND p.sector = a.sector AND p.object_id = a.object_id
        )))},
        bind => [$id], result => { scope => 'visible', alliance_id => 0 + $id },
    };
}

# Resolve a sector, system or universe scope for public search and summary queries.
sub _location ($params) {
    return { error => 'Choose either a system or a sector, not both' }
        if exists($params->{sector}) && exists($params->{system});
    if (exists $params->{system}) {
        my $range = Skynet::Sector::system_range($params->{system});
        return { error => 'Enter a system name such as Odia or a numeric system ID' } unless $range;
        my $id = Skynet::Sector::system_number($params->{system});
        return {
            where => ['a.sector BETWEEN ? AND ?'], bind => $range,
            location => { type => 'system', system_id => $id,
                name => Skynet::Sector::system_name($id) // "System $id" },
        };
    }
    if (exists $params->{sector}) {
        my $id = Skynet::Sector::id($params->{sector});
        return { error => 'Enter a sector ID or a location such as Odia M-14' }
            unless defined $id;
        return {
            where => ['a.sector = ?'], bind => [$id],
            location => { type => 'sector', sector => $id, name => Skynet::Sector::label($id) },
        };
    }
    return { where => [], bind => [], location => { type => 'universe', name => 'Universe' } };
}

# Summarize authorized asteroid records and each recorded ore without paging.
# Missing ore entries are not counted as zero-valued scans.
sub summary ($self, $params) {
    my $location = _location($params);
    return { ok => 0, error => $location->{error} } if $location->{error};
    my $visibility = $self->_visibility($params);
    return { ok => 0, error => $visibility->{error} } if $visibility->{error};
    my $where = join(' AND ', $visibility->{where}, @{ $location->{where} });
    my @bind = (@{ $visibility->{bind} }, @{ $location->{bind} });
    my $dbh = $self->{dbh};
    my $system = '(a.sector - 1) / ' . Skynet::Sector::SECTORS_PER_SYSTEM() . ' + 1';
    my ($asteroids, $sectors, $systems, $with_ore) = $dbh->selectrow_array(qq{
        SELECT count(*), count(DISTINCT a.sector), count(DISTINCT $system),
               coalesce(sum(EXISTS(SELECT 1 FROM asteroid_ores o WHERE o.asteroid_id = a.id)), 0)
        FROM asteroids AS a WHERE $where
    }, undef, @bind);
    my $rows = $dbh->selectall_arrayref(qq{
        SELECT o.ore, count(*), min(o.percentage), max(o.percentage), round(avg(o.percentage), 2)
        FROM asteroids AS a JOIN asteroid_ores AS o ON o.asteroid_id = a.id
        WHERE $where GROUP BY o.ore
    }, undef, @bind);
    my %ores = map {
        $_->[0] => { count => 0 + $_->[1], min_percentage => 0 + $_->[2],
            max_percentage => 0 + $_->[3], average_percentage => 0 + $_->[4] }
    } @$rows;
    return { ok => 1, result => {
        %{ $visibility->{result} }, location => $location->{location},
        asteroid_count => 0 + $asteroids, sector_count => 0 + $sectors, system_count => 0 + $systems,
        asteroids_with_ore => 0 + $with_ore, asteroids_without_ore => $asteroids - $with_ore,
        ores => \%ores,
    } };
}

# Group the complete matching set by system or sector before applying the page limit.
# The FROM and WHERE clauses are built by search() from fixed SQL and bound values.
sub _group_search ($self, $group_by, $from, $where, $bind, $has_ore, $offset, $visibility) {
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
        next_offset => $more ? $offset + PAGE_SIZE : undef, %{$visibility->{result}},
    } };
}

# Validate a public search and return a page of individual asteroids or location summaries.
sub search ($self, $params) {
    my ($name, $minimum, $offset, $group_by) =
        @{$params}{qw(ore minimum offset group_by)};
    return { ok => 0, error => 'Group by system, sector or asteroid' }
        if exists($params->{group_by}) && (!defined($group_by) || ref($group_by)
            || $group_by !~ /\A(?:system|sector|asteroid)\z/);
    $group_by //= 'asteroid';
    my $location = _location($params);
    return { ok => 0, error => $location->{error} } if $location->{error};
    return { ok => 0, error => 'Choose a known ore type' }
        if exists($params->{ore}) && (!defined($name) || ref($name) || !$ore{$name});
    return { ok => 0, error => 'Enter a system or sector, or choose an ore type' }
        unless $location->{location}{type} ne 'universe' || defined($name) || $group_by ne 'asteroid';
    return { ok => 0, error => 'Minimum percentage requires an ore type and must be 0 to 100' }
        if exists($params->{minimum}) && (!defined($name) || !_valid_percentage($minimum));
    $minimum //= 0;
    return { ok => 0, error => 'Invalid search offset' }
        if exists($params->{offset}) && (!defined($offset) || ref($offset)
            || $offset !~ /\A(?:0|[1-9][0-9]{0,8})\z/);
    $offset //= 0;

    my $visibility = $self->_visibility($params);
    return { ok => 0, error => $visibility->{error} } if $visibility->{error};
    my @where = ($visibility->{where}, @{ $location->{where} });
    my @bind = (@{ $visibility->{bind} }, @{ $location->{bind} });
    my ($from, $order);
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
    # Apply the same authorization and filters whether grouping or listing individual rocks.
    return $self->_group_search($group_by, $from, \@where, \@bind, defined($name), $offset, $visibility)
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
        next_offset => $more ? $offset + PAGE_SIZE : undef, %{$visibility->{result}},
    } };
}

1;
