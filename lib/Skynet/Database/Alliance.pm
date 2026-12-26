package Skynet::Database::Alliance;

use v5.36;

# Keep SQLite alliance queries and membership checks in the worker.
sub new ($class, $dbh) { bless { dbh => $dbh }, $class }

# Add the alliance, character membership, and invitation tables to schema version 3.
sub create_schema ($class, $dbh) {
    $dbh->do(q{
        CREATE TABLE alliances (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL COLLATE NOCASE UNIQUE,
            admin_character_id INTEGER NOT NULL REFERENCES characters(id)
        )
    });
    $dbh->do('ALTER TABLE characters ADD COLUMN alliance_id INTEGER REFERENCES alliances(id)');
    $dbh->do('CREATE INDEX characters_alliance_id ON characters(alliance_id)');
    $dbh->do('CREATE INDEX characters_name ON characters(name)');
    $dbh->do(q{
        CREATE TABLE alliance_invitations (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            alliance_id INTEGER NOT NULL REFERENCES alliances(id),
            character_id INTEGER NOT NULL REFERENCES characters(id),
            invited_by INTEGER NOT NULL REFERENCES characters(id),
            UNIQUE (alliance_id, character_id)
        )
    });
    $dbh->do('CREATE INDEX invitations_character_id ON alliance_invitations(character_id)');
}

# Resolve membership from SQLite using the trusted selected character and owner IDs.
sub _member ($self, $p) {
    return $self->{dbh}->selectrow_hashref(q{
        SELECT c.id, c.alliance_id, a.name AS alliance_name, a.admin_character_id
        FROM characters c LEFT JOIN alliances a ON a.id = c.alliance_id
        WHERE c.id = ? AND c.player_id = ?
    }, undef, $p->{character_id}, $p->{player_id});
}

# Return an operation failure without exposing SQL errors.
sub _error ($self, $message) { return { ok => 0, error => $message } }

# Return an operation's successful result.
sub _ok ($self, %result) { return { ok => 1, result => \%result } }

# Run a membership change atomically; the worker rolls back exceptions.
sub _transaction ($self, $work) {
    my $dbh = $self->{dbh};
    $dbh->begin_work;
    my $reply = $work->();
    $reply->{ok} ? $dbh->commit : $dbh->rollback;
    return $reply;
}

# Check whether the selected character is the administrator of its own alliance.
sub _admin ($self, $member) {
    return $member && defined($member->{alliance_id})
        && $member->{admin_character_id} == $member->{id};
}

# Read the selected character's current alliance and its member list.
sub status ($self, $p) {
    my $member = $self->_member($p) or return $self->_error('Character not found');
    return $self->_ok(alliance => undef, members => []) unless defined $member->{alliance_id};
    my $members = $self->{dbh}->selectall_arrayref(q{
        SELECT id, name, CASE WHEN id = ? THEN 'administrator' ELSE 'member' END AS role
        FROM characters WHERE alliance_id = ? ORDER BY name, id
    }, { Slice => {} }, $member->{admin_character_id}, $member->{alliance_id});
    return $self->_ok(alliance => {
        id => $member->{alliance_id}, name => $member->{alliance_name},
        admin_character_id => $member->{admin_character_id},
        role => $self->_admin($member) ? 'administrator' : 'member',
    }, members => $members);
}

# Create a uniquely named alliance and make the selected character its administrator.
sub create ($self, $p) {
    return $self->_transaction(sub {
        my $member = $self->_member($p) or return $self->_error('Character not found');
        return $self->_error('Character already belongs to an alliance') if defined $member->{alliance_id};
        my $dbh = $self->{dbh};
        my $inserted = $dbh->do(q{
            INSERT INTO alliances (name, admin_character_id) VALUES (?, ?)
            ON CONFLICT(name) DO NOTHING
        }, undef, $p->{name}, $member->{id});
        return $self->_error('Alliance name already in use') unless $inserted > 0;
        my $id = $dbh->sqlite_last_insert_rowid;
        $dbh->do('UPDATE characters SET alliance_id = ? WHERE id = ?', undef, $id, $member->{id});
        $dbh->do('DELETE FROM alliance_invitations WHERE character_id = ?', undef, $member->{id});
        return $self->status($p);
    });
}

# Find linked characters by name without revealing their account credentials or usernames.
sub find_character ($self, $p) {
    return $self->_error('Character not found') unless $self->_member($p);
    my $characters = $self->{dbh}->selectall_arrayref(
        'SELECT id, name FROM characters WHERE name = ? ORDER BY id LIMIT 100',
        { Slice => {} }, $p->{name},
    );
    return $self->_ok(characters => $characters);
}

# Invite an unallied character; only the administrator may invite for now.
sub invite ($self, $p) {
    return $self->_transaction(sub {
        my $member = $self->_member($p);
        return $self->_error('Alliance administrator required') unless $self->_admin($member);
        my $dbh = $self->{dbh};
        my $target = $dbh->selectrow_hashref(
            'SELECT id, name, alliance_id FROM characters WHERE id = ?', undef, $p->{target_character_id},
        ) or return $self->_error('Target character not found');
        return $self->_error('Target already belongs to an alliance') if defined $target->{alliance_id};
        my $inserted = $dbh->do(q{
            INSERT INTO alliance_invitations (alliance_id, character_id, invited_by) VALUES (?, ?, ?)
            ON CONFLICT(alliance_id, character_id) DO NOTHING
        }, undef, $member->{alliance_id}, $target->{id}, $member->{id});
        return $self->_error('Invitation already exists') unless $inserted > 0;
        return $self->_ok(invitation => {
            id => 0 + $dbh->sqlite_last_insert_rowid, character_id => $target->{id},
            alliance_id => $member->{alliance_id},
        });
    });
}

# List invitations addressed only to the selected character.
sub invitations ($self, $p) {
    my $member = $self->_member($p) or return $self->_error('Character not found');
    return $self->_ok(invitations => $self->{dbh}->selectall_arrayref(q{
        SELECT i.id, i.alliance_id, a.name AS alliance_name, c.name AS invited_by
        FROM alliance_invitations i JOIN alliances a ON a.id = i.alliance_id
        JOIN characters c ON i.invited_by = c.id WHERE i.character_id = ? ORDER BY i.id
    }, { Slice => {} }, $member->{id}));
}

# Accept one's own invitation and clear other pending invitations on joining.
sub accept ($self, $p) {
    return $self->_transaction(sub {
        my $member = $self->_member($p) or return $self->_error('Character not found');
        return $self->_error('Character already belongs to an alliance') if defined $member->{alliance_id};
        my $dbh = $self->{dbh};
        my ($alliance) = $dbh->selectrow_array(
            'SELECT alliance_id FROM alliance_invitations WHERE id = ? AND character_id = ?',
            undef, $p->{invitation_id}, $member->{id},
        );
        return $self->_error('Invitation not found') unless defined $alliance;
        $dbh->do('UPDATE characters SET alliance_id = ? WHERE id = ?', undef, $alliance, $member->{id});
        $dbh->do('DELETE FROM alliance_invitations WHERE character_id = ?', undef, $member->{id});
        return $self->status($p);
    });
}

# Decline only an invitation addressed to the selected character.
sub decline ($self, $p) {
    my $member = $self->_member($p) or return $self->_error('Character not found');
    my $deleted = $self->{dbh}->do(
        'DELETE FROM alliance_invitations WHERE id = ? AND character_id = ?',
        undef, $p->{invitation_id}, $member->{id},
    );
    return $self->_error('Invitation not found') unless $deleted > 0;
    return $self->_ok();
}

# Let a regular member leave; keep the administrator in place until transfer is implemented.
sub leave ($self, $p) {
    return $self->_transaction(sub {
        my $member = $self->_member($p) or return $self->_error('Character not found');
        return $self->_error('Character is not in an alliance') unless defined $member->{alliance_id};
        return $self->_error('Administrator cannot leave until administration is transferred')
            if $self->_admin($member);
        $self->{dbh}->do('UPDATE characters SET alliance_id = NULL WHERE id = ?', undef, $member->{id});
        return $self->status($p);
    });
}

# Allow only the administrator to remove another member of that same alliance.
sub remove ($self, $p) {
    return $self->_transaction(sub {
        my $member = $self->_member($p);
        return $self->_error('Alliance administrator required') unless $self->_admin($member);
        return $self->_error('Cannot remove the administrator') if $member->{id} == $p->{target_character_id};
        my $updated = $self->{dbh}->do(q{
            UPDATE characters SET alliance_id = NULL WHERE id = ? AND alliance_id = ?
        }, undef, $p->{target_character_id}, $member->{alliance_id});
        return $self->_error('Target is not a member of this alliance') unless $updated > 0;
        return $self->status($p);
    });
}

1;
