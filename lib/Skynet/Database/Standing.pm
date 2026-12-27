package Skynet::Database::Standing;

use v5.36;
use Skynet::Protocol;

# Keep alliance standings in the SQLite worker.
sub new ($class, $dbh, $alliances) {
    return bless { dbh => $dbh, alliances => $alliances }, $class;
}

# Create persistent, per-alliance character standings and a change revision.
sub create_schema ($class, $dbh) {
    $dbh->do('ALTER TABLE alliances ADD COLUMN standing_revision INTEGER NOT NULL DEFAULT 0');
    $dbh->do(q{
        CREATE TABLE alliance_standings (
            alliance_id INTEGER NOT NULL REFERENCES alliances(id) ON DELETE CASCADE,
            name TEXT NOT NULL COLLATE NOCASE,
            standing TEXT NOT NULL CHECK (standing IN ('ally', 'neutral', 'kos')),
            note TEXT NOT NULL,
            PRIMARY KEY (alliance_id, name)
        )
    });
}

# Replace the v10 table with one row containing independent standing and warranty fields.
# Preserve existing records and the per-alliance cache revision.
sub migrate_v10 ($class, $dbh) {
    $dbh->do(q{
        CREATE TABLE alliance_standings_v11 (
            alliance_id INTEGER NOT NULL REFERENCES alliances(id) ON DELETE CASCADE,
            name TEXT NOT NULL COLLATE NOCASE,
            standing TEXT CHECK (standing IN ('ally', 'neutral', 'kos')),
            note TEXT NOT NULL DEFAULT '',
            warranty_expires_at INTEGER CHECK (warranty_expires_at > 0),
            CHECK (standing IS NOT NULL OR warranty_expires_at IS NOT NULL),
            PRIMARY KEY (alliance_id, name)
        )
    });
    $dbh->do(q{
        INSERT INTO alliance_standings_v11 (alliance_id, name, standing, note)
        SELECT alliance_id, name, standing, note FROM alliance_standings
    });
    $dbh->do('DROP TABLE alliance_standings');
    $dbh->do('ALTER TABLE alliance_standings_v11 RENAME TO alliance_standings');
}

# Remove the optional warranty field when no warranty has ever been recorded or it was revoked.
sub _public_record ($row) {
    return unless $row;
    delete $row->{warranty_expires_at} unless defined $row->{warranty_expires_at};
    return $row;
}

# Read the complete record for one alliance and character, if any.
sub _record ($self, $id, $name) {
    return _public_record($self->{dbh}->selectrow_hashref(q{
        SELECT name, standing, note, warranty_expires_at
        FROM alliance_standings WHERE alliance_id = ? AND name = ?
    }, undef, $id, $name));
}

# Check the caller's current membership and grant, including the expected alliance.
sub _authorize ($self, $p, $permission, $receive = 0) {
    return $self->{alliances}->authorize({
        %$p, permission => $permission,
        ($receive ? (receive_permission => 'standing_read') : ()),
    });
}

# Read the revision that describes the current collection.
sub _revision ($self, $id) {
    return 0 + $self->{dbh}->selectrow_array(
        'SELECT standing_revision FROM alliances WHERE id = ?', undef, $id);
}

# Read a single name; an absent record means unknown, not neutral.
sub get ($self, $p) {
    my $auth = $self->_authorize($p, 'standing_read');
    return $auth unless $auth->{ok};
    my $id = $auth->{result}{alliance_id};
    my $row = $self->_record($id, $p->{name});
    return { ok => 1, result => { alliance_id => $id, revision => $self->_revision($id),
        server_time => time, record => $row } };
}

# Return a bounded name-ordered page; reject continuations from older revisions.
sub list ($self, $p) {
    my $auth = $self->_authorize($p, 'standing_read');
    return $auth unless $auth->{ok};
    my $id = $auth->{result}{alliance_id};
    my $revision = $self->_revision($id);
    return { ok => 0, error => 'Standings changed; restart list' }
        if defined($p->{revision}) && $p->{revision} != $revision;
    my $rows = $self->{dbh}->selectall_arrayref(q{
        SELECT name, standing, note, warranty_expires_at FROM alliance_standings
        WHERE alliance_id = ? AND name > ? ORDER BY name LIMIT 17
    }, { Slice => {} }, $id, $p->{after} // '');
    my $more = @$rows > 16;
    pop @$rows if $more;
    _public_record($_) for @$rows;
    return { ok => 1, result => { alliance_id => $id, revision => $revision, server_time => time,
        records => $rows, next_after => $more ? $rows->[-1]{name} : undef } };
}

# Change one part of the record under the proper grant, with a single cache revision.
sub _change ($self, $p, $operation) {
    my $dbh = $self->{dbh};
    $dbh->begin_work;
    my $permission = $operation =~ /\Awarranty_/ ? 'warranty_write' : 'standing_write';
    my $auth = $self->_authorize($p, $permission, 1);
    unless ($auth->{ok}) {
        $dbh->rollback;
        return $auth;
    }
    my $id = $auth->{result}{alliance_id};
    my $now = time;
    if ($operation eq 'standing_remove') {
        # Delete empty rows, but never cancel a warranty when removing a standing.
        $dbh->do(q{DELETE FROM alliance_standings
            WHERE alliance_id = ? AND name = ? AND warranty_expires_at IS NULL},
            undef, $id, $p->{name});
        $dbh->do(q{UPDATE alliance_standings SET standing = NULL, note = ''
            WHERE alliance_id = ? AND name = ?}, undef, $id, $p->{name});
    }
    elsif ($operation eq 'standing_set') {
        $dbh->do(q{
            INSERT INTO alliance_standings (alliance_id, name, standing, note) VALUES (?, ?, ?, ?)
            ON CONFLICT(alliance_id, name) DO UPDATE SET name = excluded.name,
                standing = excluded.standing, note = excluded.note
        }, undef, $id, @$p{qw(name standing note)});
    }
    elsif ($operation eq 'warranty_grant') {
        my ($old) = $dbh->selectrow_array(q{
            SELECT warranty_expires_at FROM alliance_standings WHERE alliance_id = ? AND name = ?
        }, undef, $id, $p->{name});
        my $expires = (defined($old) && $old > $now ? $old : $now) + $p->{duration_seconds};
        $dbh->do(q{
            INSERT INTO alliance_standings (alliance_id, name, warranty_expires_at) VALUES (?, ?, ?)
            ON CONFLICT(alliance_id, name) DO UPDATE SET warranty_expires_at = excluded.warranty_expires_at
        }, undef, $id, $p->{name}, $expires);
    }
    elsif ($operation eq 'warranty_revoke') {
        $dbh->do(q{DELETE FROM alliance_standings
            WHERE alliance_id = ? AND name = ? AND standing IS NULL}, undef, $id, $p->{name});
        $dbh->do(q{UPDATE alliance_standings SET warranty_expires_at = NULL
            WHERE alliance_id = ? AND name = ?}, undef, $id, $p->{name});
    }
    else { die "Unsupported standing mutation\n" }
    my $record = $self->_record($id, $p->{name});
    $dbh->do('UPDATE alliances SET standing_revision = standing_revision + 1 WHERE id = ?', undef, $id);
    my $revision = $self->_revision($id);
    $dbh->commit;
    return { ok => 1, result => { alliance_id => $id, revision => $revision, server_time => time,
        name => $p->{name}, record => $record, character_ids => $auth->{result}{character_ids} } };
}

# Assign or update a standing without affecting its warranty.
sub set ($self, $p) { return $self->_change($p, 'standing_set') }

# Remove the underlying standing without affecting its warranty.
sub remove ($self, $p) { return $self->_change($p, 'standing_remove') }

# Start or extend a warranty without affecting the standing.
sub warranty_grant ($self, $p) {
    my $duration = $p->{duration_seconds};
    return { ok => 0, error => 'Invalid warranty duration' }
        unless defined($duration) && !ref($duration) && $duration =~ /\A[1-9][0-9]{0,8}\z/
            && $duration <= Skynet::Protocol::MAX_WARRANTY_SECONDS;
    return $self->_change($p, 'warranty_grant');
}

# Revoke a warranty without affecting the standing.
sub warranty_revoke ($self, $p) { return $self->_change($p, 'warranty_revoke') }

1;
