package Skynet::Database::Alliance;

use v5.36;
use Skynet::Appearance;

# Only named permissions implemented by the server may be granted.
my @DEFAULT_PERMISSIONS = qw(asteroid_read asteroid_write presence_read sighting_receive sighting_report standing_read);
my @PERMISSIONS = sort(@DEFAULT_PERMISSIONS, 'invite', 'standing_write', 'warranty_write');
my %PERMISSION = map { $_ => 1 } @PERMISSIONS;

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

# Add named grants in schema version 4 without granting powers to existing members.
sub create_permissions_schema ($class, $dbh) {
    $dbh->do(q{
        CREATE TABLE alliance_permissions (
            alliance_id INTEGER NOT NULL REFERENCES alliances(id) ON DELETE CASCADE,
            character_id INTEGER NOT NULL REFERENCES characters(id) ON DELETE CASCADE,
            permission TEXT NOT NULL,
            PRIMARY KEY (alliance_id, character_id, permission)
        )
    });
}

# Store offers until the receiving administrator accepts or declines them.
sub create_contribution_schema ($class, $dbh) {
    $dbh->do(q{
        CREATE TABLE alliance_asteroid_offers (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            source_id INTEGER NOT NULL REFERENCES alliances(id) ON DELETE CASCADE,
            target_id INTEGER NOT NULL REFERENCES alliances(id) ON DELETE CASCADE,
            state TEXT NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'accepted', 'declined', 'cancelled')),
            copied INTEGER NOT NULL DEFAULT 0,
            CHECK (source_id <> target_id),
            UNIQUE (source_id, target_id)
        )
    });
    $dbh->do('CREATE INDEX asteroid_offers_target ON alliance_asteroid_offers(target_id)');
}

# Give existing ordinary members a newly introduced default permission once.
sub seed_member_permission ($class, $dbh, $permission) {
    $dbh->do(q{
        INSERT INTO alliance_permissions (alliance_id, character_id, permission)
        SELECT c.alliance_id, c.id, ?
        FROM characters c JOIN alliances a ON a.id = c.alliance_id
        WHERE c.id <> a.admin_character_id
        ON CONFLICT DO NOTHING
    }, undef, $permission);
}

# Resolve membership from SQLite using the trusted selected character and owner IDs.
sub _member ($self, $p) {
    return $self->{dbh}->selectrow_hashref(q{
        SELECT c.id, c.alliance_id, a.name AS alliance_name, a.admin_character_id
        FROM characters c LEFT JOIN alliances a ON a.id = c.alliance_id
        WHERE c.id = ? AND c.player_id = ? AND c.retired_at IS NULL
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

# Check current authority in SQLite; the administrator has all implemented permissions.
sub _allowed ($self, $member, $permission) {
    return 0 unless $member && defined($member->{alliance_id}) && $PERMISSION{$permission};
    return 1 if $self->_admin($member);
    my ($granted) = $self->{dbh}->selectrow_array(q{
        SELECT 1 FROM alliance_permissions
        WHERE alliance_id = ? AND character_id = ? AND permission = ?
    }, undef, $member->{alliance_id}, $member->{id}, $permission);
    return $granted ? 1 : 0;
}

# Return current membership and authorization, distinguishing no alliance from no character.
sub membership ($self, $params, $permission) {
    return unless defined($params->{player_id}) && defined($params->{character_id});
    my $member = $self->_member($params) or return;
    return { alliance_id => $member->{alliance_id},
        allowed => $self->_allowed($member, $permission) };
}

# Return the current alliance ID only when the trusted character has this permission.
sub authorized_alliance ($self, $params, $permission) {
    my $membership = $self->membership($params, $permission);
    return $membership && $membership->{allowed} ? $membership->{alliance_id} : undef;
}

# Report both independent sighting grants, including for an unallied character.
sub sighting_access ($self, $params) {
    my $member = $self->_member($params) or return $self->_error('Character not found');
    return $self->_ok(alliance_id => $member->{alliance_id},
        can_report => $self->_allowed($member, 'sighting_report'),
        can_receive => $self->_allowed($member, 'sighting_receive'));
}

# Authorize an alliance request and optionally select recipients with a named permission.
sub authorize ($self, $params) {
    my $member = $self->_member($params);
    return $self->_error('Confirmed alliance membership required')
        unless $member && defined($member->{alliance_id}) && defined($params->{alliance_id})
            && $member->{alliance_id} == $params->{alliance_id};
    return $self->_error('Alliance permission required: ' . $params->{permission})
        unless $self->_allowed($member, $params->{permission});
    my %result = (alliance_id => $member->{alliance_id});
    if (exists $params->{receive_permission}) {
        my $permission = $params->{receive_permission};
        return $self->_error('Unknown alliance permission')
            unless defined($permission) && $PERMISSION{$permission};
        $result{character_ids} = $self->{dbh}->selectcol_arrayref(q{
            SELECT c.id FROM characters c
            WHERE c.alliance_id = ? AND (c.id = ? OR EXISTS (
                SELECT 1 FROM alliance_permissions p
                WHERE p.alliance_id = c.alliance_id AND p.character_id = c.id AND p.permission = ?
            ))
        }, undef, $member->{alliance_id}, $member->{admin_character_id}, $permission);
    }
    return $self->_ok(%result);
}

# Delete membership-specific grants when a character leaves or is removed.
sub _clear_permissions ($self, $alliance_id, $character_id) {
    $self->{dbh}->do(q{
        DELETE FROM alliance_permissions WHERE alliance_id = ? AND character_id = ?
    }, undef, $alliance_id, $character_id);
}

# Read the selected character's current alliance, members, and effective permissions.
sub status ($self, $p) {
    my $member = $self->_member($p) or return $self->_error('Character not found');
    return $self->_ok(alliance => undef, members => []) unless defined $member->{alliance_id};
    my $members = $self->{dbh}->selectall_arrayref(q{
        SELECT id, name, faction_id, guild_tag, CASE WHEN id = ? THEN 'administrator' ELSE 'member' END AS role
        FROM characters WHERE alliance_id = ? ORDER BY name, id
    }, { Slice => {} }, $member->{admin_character_id}, $member->{alliance_id});
    my $grants = $self->{dbh}->selectall_arrayref(q{
        SELECT character_id, permission FROM alliance_permissions
        WHERE alliance_id = ? ORDER BY permission
    }, { Slice => {} }, $member->{alliance_id});
    my %permissions;
    for my $grant (@$grants) {
        push @{ $permissions{$grant->{character_id}} }, $grant->{permission}
            if $PERMISSION{$grant->{permission}};
    }
    my $effective = [];
    for my $row (@$members) {
        Skynet::Appearance::clean($row);
        $row->{permissions} = $row->{role} eq 'administrator'
            ? [@PERMISSIONS] : ($permissions{$row->{id}} // []);
        $effective = $row->{permissions} if $row->{id} == $member->{id};
    }
    return $self->_ok(alliance => {
        id => $member->{alliance_id}, name => $member->{alliance_name},
        admin_character_id => $member->{admin_character_id},
        role => $self->_admin($member) ? 'administrator' : 'member',
        permissions => $effective,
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
        'SELECT id, name, faction_id, guild_tag FROM characters WHERE name = ? AND retired_at IS NULL ORDER BY id LIMIT 100',
        { Slice => {} }, $p->{name},
    );
    Skynet::Appearance::clean($_) for @$characters;
    return $self->_ok(characters => $characters);
}

# Invite a character outside the sender's alliance when invitation is permitted.
sub invite ($self, $p) {
    return $self->_transaction(sub {
        my $member = $self->_member($p);
        return $self->_error('Alliance invitation permission required') unless $self->_allowed($member, 'invite');
        my $dbh = $self->{dbh};
        my $target = $dbh->selectrow_hashref(
            'SELECT id, name, alliance_id FROM characters WHERE id = ? AND retired_at IS NULL', undef, $p->{target_character_id},
        ) or return $self->_error('Target character not found');
        return $self->_error('Target already belongs to this alliance')
            if defined($target->{alliance_id}) && $target->{alliance_id} == $member->{alliance_id};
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
    my $invitations = $self->{dbh}->selectall_arrayref(q{
        SELECT i.id, i.alliance_id, a.name AS alliance_name, c.name AS invited_by,
               c.faction_id AS invited_by_faction_id, c.guild_tag AS invited_by_guild_tag
        FROM alliance_invitations i JOIN alliances a ON a.id = i.alliance_id
        JOIN characters c ON i.invited_by = c.id WHERE i.character_id = ? ORDER BY i.id
    }, { Slice => {} }, $member->{id});
    Skynet::Appearance::clean($_, "invited_by_") for @$invitations;
    return $self->_ok(invitations => $invitations);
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
        # Regular members receive the default grants on joining.
        for my $permission (@DEFAULT_PERMISSIONS) {
            $dbh->do(q{
                INSERT INTO alliance_permissions (alliance_id, character_id, permission)
                VALUES (?, ?, ?)
            }, undef, $alliance, $member->{id}, $permission);
        }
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

# Let a regular member leave; an administrator must transfer authority first.
sub leave ($self, $p) {
    return $self->_transaction(sub {
        my $member = $self->_member($p) or return $self->_error('Character not found');
        return $self->_error('Character is not in an alliance') unless defined $member->{alliance_id};
        return $self->_error('Administrator cannot leave until administration is transferred')
            if $self->_admin($member);
        $self->_clear_permissions($member->{alliance_id}, $member->{id});
        $self->{dbh}->do('UPDATE characters SET alliance_id = NULL WHERE id = ?', undef, $member->{id});
        return $self->status($p);
    });
}

# Verify current ownership, administrator authority and the alliance shown
# when the website asked for confirmation. Never act on a different alliance.
sub _contribution_admin ($self, $p) {
    my $member = $self->_member($p);
    return ($self->_error('Alliance administrator required')) unless $self->_admin($member);
    return ($self->_error('Alliance membership changed; refresh'))
        unless defined($p->{alliance_id}) && $p->{alliance_id} == $member->{alliance_id};
    return (undef, $member);
}

# Copy complete ore maps only for missing rocks. Public rocks already count
# as known to every alliance. The caller owns the transaction.
sub _copy_asteroids ($self, $source, $destination) {
    my $dbh = $self->{dbh};
    $dbh->do(q{
        CREATE TEMP TABLE skynet_contribution AS
        SELECT a.id, a.sector, a.object_id FROM asteroids a
        WHERE a.alliance_id = ? AND NOT EXISTS (
            SELECT 1 FROM asteroids d WHERE d.sector = a.sector
                AND d.object_id = a.object_id AND d.alliance_id IS NULL
        ) AND NOT EXISTS (
            SELECT 1 FROM asteroids d WHERE d.sector = a.sector
                AND d.object_id = a.object_id AND d.alliance_id = ?
        )
    }, undef, $source, $destination);
    my ($count) = $dbh->selectrow_array('SELECT count(*) FROM skynet_contribution');
    $dbh->do(q{
        INSERT INTO asteroids (sector, object_id, alliance_id)
        SELECT sector, object_id, ? FROM skynet_contribution
    }, undef, $destination);
    # Use the appropriate partial index rather than searching all asteroids.
    my $owner = defined($destination) ? 'd.alliance_id = ?' : 'd.alliance_id IS NULL';
    $dbh->do(qq{
        INSERT INTO asteroid_ores (asteroid_id, ore, percentage)
        SELECT d.id, o.ore, o.percentage FROM skynet_contribution c
        JOIN asteroid_ores o ON o.asteroid_id = c.id
        JOIN asteroids d ON d.sector = c.sector AND d.object_id = c.object_id
            AND $owner
    }, undef, defined($destination) ? ($destination) : ());
    $dbh->do('DROP TABLE skynet_contribution');
    return 0 + $count;
}

sub contribute_public ($self, $p) {
    return $self->_transaction(sub {
        my ($error, $member) = $self->_contribution_admin($p);
        return $error if $error;
        return $self->_ok(copied => $self->_copy_asteroids($member->{alliance_id}, undef));
    });
}

# Only administrators of the two alliances may see their offers.
sub contribution_list ($self, $p) {
    my ($error, $member) = $self->_contribution_admin($p);
    return $error if $error;
    my $id = $member->{alliance_id};
    my $offers = $self->{dbh}->selectall_arrayref(q{
        SELECT o.id, o.state, o.copied, s.name AS source_name, t.name AS target_name,
            CASE WHEN o.source_id = ? THEN 'outgoing' ELSE 'incoming' END AS direction
        FROM alliance_asteroid_offers o
        JOIN alliances s ON s.id = o.source_id
        JOIN alliances t ON t.id = o.target_id
        WHERE o.source_id = ? OR o.target_id = ?
        ORDER BY o.state <> 'pending', o.id DESC
    }, { Slice => {} }, $id, $id, $id);
    return $self->_ok(offers => $offers);
}

# A pending offer grants no read or write access to either alliance.
sub contribution_offer ($self, $p) {
    return $self->_transaction(sub {
        my ($error, $member) = $self->_contribution_admin($p);
        return $error if $error;
        my $source = $member->{alliance_id};
        my $dbh = $self->{dbh};
        my ($target) = $dbh->selectrow_array('SELECT id FROM alliances WHERE name = ?', undef, $p->{name});
        return $self->_error('Target alliance not found') unless defined $target;
        return $self->_error('Cannot contribute to your own alliance') if $target == $source;
        my ($state) = $dbh->selectrow_array(q{
            SELECT state FROM alliance_asteroid_offers WHERE source_id = ? AND target_id = ?
        }, undef, $source, $target);
        return $self->_error('Contribution offer already pending') if defined($state) && $state eq 'pending';
        # A new offer must have a new ID. A stale acceptance can never
        # accept a replacement offer.
        $dbh->do('DELETE FROM alliance_asteroid_offers WHERE source_id = ? AND target_id = ?', undef, $source, $target);
        $dbh->do('INSERT INTO alliance_asteroid_offers (source_id, target_id) VALUES (?, ?)', undef, $source, $target);
        return $self->_ok();
    });
}

sub _resolve_contribution ($self, $p, $state) {
    return $self->_transaction(sub {
        my ($error, $member) = $self->_contribution_admin($p);
        return $error if $error;
        my $id = $member->{alliance_id};
        my $dbh = $self->{dbh};
        my $offer = $dbh->selectrow_hashref(q{
            SELECT source_id, target_id FROM alliance_asteroid_offers WHERE id = ? AND state = 'pending'
        }, undef, $p->{offer_id});
        return $self->_error('Contribution offer not found') unless $offer
            && $id == ($state eq 'cancelled' ? $offer->{source_id} : $offer->{target_id});
        my $copied = $state eq 'accepted'
            ? $self->_copy_asteroids($offer->{source_id}, $offer->{target_id}) : 0;
        $dbh->do('UPDATE alliance_asteroid_offers SET state = ?, copied = ? WHERE id = ?',
            undef, $state, $copied, $p->{offer_id});
        return $self->_ok(copied => $copied);
    });
}

sub contribution_accept ($self, $p) { return $self->_resolve_contribution($p, 'accepted') }
sub contribution_decline ($self, $p) { return $self->_resolve_contribution($p, 'declined') }
sub contribution_cancel ($self, $p) { return $self->_resolve_contribution($p, 'cancelled') }

# Disband only a sole-member alliance. Publication and cleanup must either
# both succeed or both roll back. Never delete a public asteroid record.
sub disband ($self, $p) {
    return $self->_transaction(sub {
        my ($error, $member) = $self->_contribution_admin($p);
        return $error if $error;
        return $self->_error('Invalid disband disposition')
            unless defined($p->{disposition}) && $p->{disposition} =~ /\A(?:public|discard)\z/;
        my $dbh = $self->{dbh};
        my $id = $member->{alliance_id};
        my ($others) = $dbh->selectrow_array('SELECT count(*) FROM characters WHERE alliance_id = ? AND id <> ?',
            undef, $id, $member->{id});
        return $self->_error('Transfer administration before disbanding') if $others;
        my ($pending) = $dbh->selectrow_array(q{
            SELECT count(*) FROM alliance_asteroid_offers
            WHERE state = 'pending' AND (source_id = ? OR target_id = ?)
        }, undef, $id, $id);
        return $self->_error('Resolve pending contribution offers before disbanding') if $pending;
        my $copied = $p->{disposition} eq 'public' ? $self->_copy_asteroids($id, undef) : 0;
        $dbh->do('DELETE FROM asteroids WHERE alliance_id = ?', undef, $id);
        $dbh->do('DELETE FROM alliance_invitations WHERE alliance_id = ?', undef, $id);
        $dbh->do('UPDATE characters SET alliance_id = NULL WHERE id = ?', undef, $member->{id});
        # Cascades remove alliance standings, warranties, grants and offers.
        $dbh->do('DELETE FROM alliances WHERE id = ?', undef, $id);
        return $self->_ok(alliance => undef, members => [], copied => $copied);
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
        $self->_clear_permissions($member->{alliance_id}, $p->{target_character_id});
        return $self->status($p);
    });
}

# Transfer authority without changing the alliance or its membership.
sub transfer ($self, $p) {
    return $self->_transaction(sub {
        my $member = $self->_member($p);
        return $self->_error('Alliance administrator required') unless $self->_admin($member);
        my $target_id = $p->{target_character_id};
        return $self->_error('Cannot transfer administration to yourself') if $target_id == $member->{id};
        my $dbh = $self->{dbh};
        my $alliance_id = $member->{alliance_id};
        my ($target) = $dbh->selectrow_array(q{
            SELECT id FROM characters WHERE id = ? AND alliance_id = ?
        }, undef, $target_id, $alliance_id);
        return $self->_error('Target is not a member of this alliance') unless defined $target;
        $dbh->do('UPDATE alliances SET admin_character_id = ? WHERE id = ?', undef, $target_id, $alliance_id);
        # The new administrator must explicitly offer any private data.
        $dbh->do(q{UPDATE alliance_asteroid_offers SET state = 'cancelled'
            WHERE source_id = ? AND state = 'pending'}, undef, $alliance_id);
        # The new administrator has implicit authority. The former administrator
        # receives the same default grants as any newly joined member.
        $self->_clear_permissions($alliance_id, $_) for ($member->{id}, $target_id);
        for my $permission (@DEFAULT_PERMISSIONS) {
            $dbh->do(q{
                INSERT INTO alliance_permissions (alliance_id, character_id, permission)
                VALUES (?, ?, ?)
            }, undef, $alliance_id, $member->{id}, $permission);
        }
        return $self->status($p);
    });
}

# Change a supported permission on another member of the administrator's alliance.
sub _set_permission ($self, $p, $grant) {
    my $permission = $p->{permission};
    return $self->_error('Unknown alliance permission')
        unless defined($permission) && !ref($permission) && $PERMISSION{$permission};
    return $self->_transaction(sub {
        my $member = $self->_member($p);
        return $self->_error('Alliance administrator required') unless $self->_admin($member);
        my $target_id = $p->{target_character_id};
        return $self->_error('Administrator permissions are implicit') if $target_id == $member->{id};
        my $dbh = $self->{dbh};
        my ($target) = $dbh->selectrow_array(q{
            SELECT id FROM characters WHERE id = ? AND alliance_id = ?
        }, undef, $target_id, $member->{alliance_id});
        return $self->_error('Target is not a member of this alliance') unless defined $target;
        if ($grant) {
            $dbh->do(q{
                INSERT INTO alliance_permissions (alliance_id, character_id, permission)
                VALUES (?, ?, ?) ON CONFLICT DO NOTHING
            }, undef, $member->{alliance_id}, $target_id, $permission);
        }
        else {
            $dbh->do(q{
                DELETE FROM alliance_permissions
                WHERE alliance_id = ? AND character_id = ? AND permission = ?
            }, undef, $member->{alliance_id}, $target_id, $permission);
        }
        return $self->status($p);
    });
}

# Grant a named permission; granting an existing permission is harmless.
sub permission_grant ($self, $p) { return $self->_set_permission($p, 1) }

# Revoke a named permission; revoking an absent permission is harmless.
sub permission_revoke ($self, $p) { return $self->_set_permission($p, 0) }

1;
