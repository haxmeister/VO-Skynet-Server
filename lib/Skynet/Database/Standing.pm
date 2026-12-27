package Skynet::Database::Standing;

use v5.36;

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
    my $row = $self->{dbh}->selectrow_hashref(q{
        SELECT name, standing, note FROM alliance_standings WHERE alliance_id = ? AND name = ?
    }, undef, $id, $p->{name});
    return { ok => 1, result => { alliance_id => $id, revision => $self->_revision($id), record => $row } };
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
        SELECT name, standing, note FROM alliance_standings
        WHERE alliance_id = ? AND name > ? ORDER BY name LIMIT 17
    }, { Slice => {} }, $id, $p->{after} // '');
    my $more = @$rows > 16;
    pop @$rows if $more;
    return { ok => 1, result => { alliance_id => $id, revision => $revision,
        records => $rows, next_after => $more ? $rows->[-1]{name} : undef } };
}

# Commit a set or remove and select currently permitted readers in the same transaction.
sub _change ($self, $p, $remove) {
    my $dbh = $self->{dbh};
    $dbh->begin_work;
    my $auth = $self->_authorize($p, 'standing_write', 1);
    unless ($auth->{ok}) {
        $dbh->rollback;
        return $auth;
    }
    my $id = $auth->{result}{alliance_id};
    my $record;
    if ($remove) {
        $dbh->do('DELETE FROM alliance_standings WHERE alliance_id = ? AND name = ?',
            undef, $id, $p->{name});
    }
    else {
        $dbh->do(q{
            INSERT INTO alliance_standings (alliance_id, name, standing, note) VALUES (?, ?, ?, ?)
            ON CONFLICT(alliance_id, name) DO UPDATE SET name = excluded.name,
                standing = excluded.standing, note = excluded.note
        }, undef, $id, @$p{qw(name standing note)});
        $record = { map { $_ => $p->{$_} } qw(name standing note) };
    }
    $dbh->do('UPDATE alliances SET standing_revision = standing_revision + 1 WHERE id = ?', undef, $id);
    my $revision = $self->_revision($id);
    $dbh->commit;
    return { ok => 1, result => { alliance_id => $id, revision => $revision,
        name => $p->{name}, record => $record, character_ids => $auth->{result}{character_ids} } };
}

# Assign or update a standing.
sub set ($self, $p) { return $self->_change($p, 0) }

# Remove a standing, leaving the name unknown.
sub remove ($self, $p) { return $self->_change($p, 1) }

1;
