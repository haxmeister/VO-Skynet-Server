package Skynet::Database::Account;

use v5.36;
use Crypt::Argon2 0.010 qw(argon2id_pass argon2id_verify);
use Encode qw(encode_utf8);
use Skynet::Mail::Template;
use Skynet::Appearance;

# Keep account and character queries together in the database worker.
sub new ($class, $dbh) {
    return bless { dbh => $dbh }, $class;
}

# Create the account and character tables during a schema migration.
sub create_schema ($class, $dbh) {
    $dbh->do(q{
        CREATE TABLE players (
            id INTEGER PRIMARY KEY,
            username TEXT NOT NULL COLLATE NOCASE UNIQUE,
            password_hash TEXT NOT NULL
        )
    });
    $dbh->do(q{
        CREATE TABLE characters (
            id INTEGER PRIMARY KEY,
            player_id INTEGER NOT NULL REFERENCES players(id),
            name TEXT NOT NULL COLLATE NOCASE,
            UNIQUE (player_id, name)
        )
    });
}

# Add optional display data without changing character IDs or memberships.
# NULL means unknown; an empty guild tag means the character has no guild.
sub create_appearance_schema ($class, $dbh) {
    $dbh->do(q{
        ALTER TABLE characters ADD COLUMN faction_id INTEGER
        CHECK (faction_id IS NULL OR
            (typeof(faction_id) = 'integer' AND faction_id IN (1, 2, 3)))
    });
    $dbh->do(q{
        ALTER TABLE characters ADD COLUMN guild_tag TEXT
        CHECK (guild_tag IS NULL OR length(CAST(guild_tag AS BLOB)) <= 32)
    });
}

# Version 12 adds website credentials without changing existing player IDs.
# The old players.username and players.password_hash remain game-only.
sub create_web_schema ($class, $dbh) {
    $dbh->do(q{
        CREATE TABLE player_web_credentials (
            player_id INTEGER PRIMARY KEY REFERENCES players(id) ON DELETE CASCADE,
            username TEXT NOT NULL COLLATE NOCASE UNIQUE,
            password_hash TEXT NOT NULL
        )
    });
}

# Version 13 adds verified and pending email addresses without changing credentials.
# Only the hash of the outstanding verification token is stored.
sub create_email_schema ($class, $dbh) {
    $dbh->do(q{
        CREATE TABLE player_web_email (
            player_id INTEGER PRIMARY KEY REFERENCES player_web_credentials(player_id) ON DELETE CASCADE,
            verified_email TEXT,
            pending_email TEXT,
            token_hash TEXT UNIQUE,
            expires_at INTEGER,
            CHECK ((pending_email IS NULL AND token_hash IS NULL AND expires_at IS NULL)
                OR (pending_email IS NOT NULL AND token_hash IS NOT NULL AND expires_at IS NOT NULL))
        )
    });
}

# Version 14 adds independent reset tokens to verified email records.
sub create_reset_schema ($class, $dbh) {
    $dbh->do('ALTER TABLE player_web_email ADD COLUMN reset_token_hash TEXT');
    $dbh->do('ALTER TABLE player_web_email ADD COLUMN reset_expires_at INTEGER');
    $dbh->do('CREATE UNIQUE INDEX player_web_reset_token ON player_web_email(reset_token_hash)');
}

# Version 16 adds a service-wide privilege to website accounts only.
sub create_admin_schema ($class, $dbh) {
    $dbh->do(q{
        ALTER TABLE player_web_credentials
        ADD COLUMN is_admin INTEGER NOT NULL DEFAULT 0 CHECK (is_admin IN (0, 1))
    });
}

# Version 17 stores permanent VO IDs without guessing the identity of old
# characters. NULL means this record has not been linked to a VO ID yet.
sub create_vo_identity_schema ($class, $dbh) {
    $dbh->do(q{
        ALTER TABLE characters ADD COLUMN vo_character_id INTEGER
        CHECK (vo_character_id IS NULL OR
            (typeof(vo_character_id) = 'integer' AND vo_character_id BETWEEN 1 AND 999999999999999))
    });
    $dbh->do('CREATE UNIQUE INDEX characters_vo_id ON characters(vo_character_id)');
}

# Version 18 removes name-based uniqueness without changing any Skynet IDs.
# The worker disables foreign keys only around this transactional rebuild.
sub migrate_vo_identity ($class, $dbh) {
    $dbh->do(q{
        CREATE TABLE characters_new (
            id INTEGER PRIMARY KEY,
            player_id INTEGER NOT NULL REFERENCES players(id),
            name TEXT NOT NULL COLLATE NOCASE,
            alliance_id INTEGER REFERENCES alliances(id),
            vo_character_id INTEGER CHECK (vo_character_id IS NULL OR
                (typeof(vo_character_id) = 'integer' AND vo_character_id BETWEEN 1 AND 999999999999999))
        )
    });
    $dbh->do(q{
        INSERT INTO characters_new (id, player_id, name, alliance_id, vo_character_id)
        SELECT id, player_id, name, alliance_id, vo_character_id FROM characters
    });
    $dbh->do('DROP TABLE characters');
    $dbh->do('ALTER TABLE characters_new RENAME TO characters');
    $dbh->do('CREATE INDEX characters_alliance_id ON characters(alliance_id)');
    $dbh->do('CREATE INDEX characters_name ON characters(name)');
    $dbh->do('CREATE UNIQUE INDEX characters_vo_id ON characters(vo_character_id)');
    $dbh->do('CREATE UNIQUE INDEX characters_legacy_name ON characters(player_id, name) WHERE vo_character_id IS NULL');
}

# Version 19 retains a retired character's identity while removing its active context.
# Only active, unlinked development records need unique names within an account.
sub create_retirement_schema ($class, $dbh) {
    $dbh->do(q{
        ALTER TABLE characters ADD COLUMN retired_at INTEGER
        CHECK (retired_at IS NULL OR
            (typeof(retired_at) = 'integer' AND retired_at > 0 AND alliance_id IS NULL))
    });
    $dbh->do('DROP INDEX characters_legacy_name');
    $dbh->do('CREATE UNIQUE INDEX characters_legacy_name ON characters(player_id, name) WHERE vo_character_id IS NULL AND retired_at IS NULL');
}

# Version 20 makes Skynet character IDs monotonic so a stale request for a
# removed character can never target a newly created character. Previously
# retired records stay visible to administrators until explicitly removed.
sub migrate_character_removal ($class, $dbh) {
    $dbh->do(q{
        CREATE TABLE characters_new (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            player_id INTEGER NOT NULL REFERENCES players(id),
            name TEXT NOT NULL COLLATE NOCASE,
            alliance_id INTEGER REFERENCES alliances(id),
            vo_character_id INTEGER CHECK (vo_character_id IS NULL OR
                (typeof(vo_character_id) = 'integer' AND vo_character_id BETWEEN 1 AND 999999999999999)),
            retired_at INTEGER CHECK (retired_at IS NULL OR
                (typeof(retired_at) = 'integer' AND retired_at > 0 AND alliance_id IS NULL))
        )
    });
    $dbh->do(q{
        INSERT INTO characters_new (id, player_id, name, alliance_id, vo_character_id, retired_at)
        SELECT id, player_id, name, alliance_id, vo_character_id, retired_at FROM characters
    });
    $dbh->do('DROP TABLE characters');
    $dbh->do('ALTER TABLE characters_new RENAME TO characters');
    $dbh->do('CREATE INDEX characters_alliance_id ON characters(alliance_id)');
    $dbh->do('CREATE INDEX characters_name ON characters(name)');
    $dbh->do('CREATE UNIQUE INDEX characters_vo_id ON characters(vo_character_id)');
    $dbh->do('CREATE UNIQUE INDEX characters_legacy_name ON characters(player_id, name) WHERE vo_character_id IS NULL AND retired_at IS NULL');
}

sub _valid_email_request ($email, $hash) {
    return Skynet::Mail::Template::valid_address($email)
        && defined($hash) && !ref($hash) && $hash =~ /\A[0-9a-f]{64}\z/;
}

# Stage a new address without replacing a previously verified one.
sub _stage_email ($self, $id, $email, $hash) {
    my $expires = time + 86_400;
    $self->{dbh}->do(q{
        INSERT INTO player_web_email (player_id, pending_email, token_hash, expires_at)
        VALUES (?, ?, ?, ?)
        ON CONFLICT(player_id) DO UPDATE SET pending_email = excluded.pending_email,
            token_hash = excluded.token_hash, expires_at = excluded.expires_at
    }, undef, $id, $email, $hash, $expires);
}

# Read 16 random bytes from the Linux kernel for a unique password salt.
sub _salt ($self) {
    open my $random, '<:raw', '/dev/urandom' or die "Cannot open random source\n";
    my $salt = '';
    while (length($salt) < 16) {
        my $n = read($random, my $chunk, 16 - length($salt));
        die "Cannot read random source\n" unless $n;
        $salt .= $chunk;
    }
    close $random;
    return $salt;
}

# Hash password bytes using Argon2id; do not store or return the password.
sub _hash_password ($self, $password) {
    return argon2id_pass(encode_utf8($password), $self->_salt, 2, '19M', 1, 32);
}

# Create a game-only development account with a salted password hash.
sub register ($self, $params) {
    my $dbh = $self->{dbh};
    my $hash = $self->_hash_password($params->{password});
    my $inserted = $dbh->do(q{
        INSERT INTO players (username, password_hash) VALUES (?, ?)
        ON CONFLICT(username) DO NOTHING
    }, undef, $params->{username}, $hash);
    return { ok => 0, error => 'Username already in use' } unless $inserted > 0;
    return { ok => 1, result => {
        player => { id => 0 + $dbh->sqlite_last_insert_rowid, username => $params->{username} },
        character => undef,
    } };
}

# Validate credentials at this private database boundary.
sub _valid_credentials ($self, $username, $password) {
    return defined($username) && !ref($username)
        && $username =~ /\A[A-Za-z0-9_]{3,32}\z/
        && defined($password) && !ref($password) && length($password);
}

# Provision website ownership for an existing player ONCE.
# This is a trusted server-side operation, never an in-game RPC.
# Do not use a successful game login as proof of website ownership.
sub provision_web_credentials ($self, $params) {
    my ($id, $username, $password) = @$params{qw(player_id username password)};
    return { ok => 0, error => 'Invalid website credentials or player ID' }
        unless defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]{0,18}\z/
        && $self->_valid_credentials($username, $password);

    my $dbh = $self->{dbh};
    my ($game_hash) = $dbh->selectrow_array(
        'SELECT password_hash FROM players WHERE id = ?', undef, $id,
    );
    return { ok => 0, error => 'Player not found' } unless defined $game_hash;
    return { ok => 0, error => 'Website and game passwords must be different' }
        if argon2id_verify($game_hash, encode_utf8($password));

    my $hash = $self->_hash_password($password);
    my $inserted = $dbh->do(q{
        INSERT INTO player_web_credentials (player_id, username, password_hash)
        VALUES (?, ?, ?) ON CONFLICT DO NOTHING
    }, undef, $id, $username, $hash);
    return { ok => 0, error => 'Website credentials already exist or username is in use' }
        unless $inserted > 0;
    return { ok => 1, result => { player_id => 0 + $id, username => $username } };
}

# Create a new player and both sets of credentials as one private operation.
# If either username is taken, do not leave behind a partial account.
sub register_managed ($self, $params) {
    my ($game_username, $game_password, $web_username, $web_password) =
        @$params{qw(game_username game_password web_username web_password)};
    return { ok => 0, error => 'Invalid account credentials' }
        unless $self->_valid_credentials($game_username, $game_password)
        && $self->_valid_credentials($web_username, $web_password);
    return { ok => 0, error => 'Website and game passwords must be different' }
        if encode_utf8($game_password) eq encode_utf8($web_password);

    my ($email, $email_hash) = @$params{qw(email email_token_hash)};
    return { ok => 0, error => 'Invalid email address' }
        if (exists($params->{email}) || exists($params->{email_token_hash}))
        && !_valid_email_request($email, $email_hash);

    my $dbh = $self->{dbh};
    my $reply;
    $dbh->begin_work;
    my $completed = eval {
        $reply = $self->register({ username => $game_username, password => $game_password });
        if ($reply->{ok}) {
            my $player = $reply->{result}{player};
            $reply = $self->provision_web_credentials({
                player_id => $player->{id}, username => $web_username,
                password => $web_password,
            });
        }
        if ($reply->{ok}) {
            $self->_stage_email($reply->{result}{player_id}, $email, $email_hash)
                if defined $email;
            $dbh->commit;
        }
        else {
            $dbh->rollback;
        }
        1;
    };
    unless ($completed) {
        eval { $dbh->rollback unless $dbh->{AutoCommit} };
        die "Managed account registration failed\n";
    }
    return $reply;
}

# Authenticate website ownership only. Never attach a game character here.
sub login_web ($self, $params) {
    my ($username, $password) = @$params{qw(username password)};
    return { ok => 0, error => 'Invalid username or password' }
        unless $self->_valid_credentials($username, $password);
    my $account = $self->{dbh}->selectrow_hashref(
        'SELECT player_id, username, password_hash FROM player_web_credentials WHERE username = ?',
        undef, $username,
    );
    # Use a dummy hash for unknown website usernames.
    my $hash = $account ? $account->{password_hash}
        : ($self->{dummy_web_hash} //= $self->_hash_password('unknown website account'));
    my $matches = argon2id_verify($hash, encode_utf8($password));
    return { ok => 0, error => 'Invalid username or password' }
        unless $account && $matches;
    delete $account->{password_hash};
    return { ok => 1, result => $account };
}

# Read account details for the trusted website session's player ID.
# Never return a password or a hash.
sub web_details ($self, $params) {
    my $account = $self->{dbh}->selectrow_hashref(q{
        SELECT p.id AS player_id, p.username AS game_username,
               w.username AS web_username, w.is_admin,
               e.verified_email AS email, e.pending_email
        FROM players p JOIN player_web_credentials w ON w.player_id = p.id
        LEFT JOIN player_web_email e ON e.player_id = p.id
        WHERE p.id = ?
    }, undef, $params->{player_id});
    return { ok => 0, error => 'Website account not found' } unless $account;
    return { ok => 1, result => $account };
}

# Authorize and read from one SQLite statement, using the caller's website
# account ID supplied by the trusted session service. Every request checks
# the current stored privilege; no administrator rights live in a session.
sub admin_accounts ($self, $params) {
    my $rows = $self->{dbh}->selectall_arrayref(q{
        SELECT p.id AS player_id, p.username AS game_username,
               w.username AS web_username, COALESCE(w.is_admin, 0) AS is_admin,
               c.id AS character_id, c.name AS character_name, c.vo_character_id, c.retired_at,
               c.faction_id, c.guild_tag
        FROM players p
        LEFT JOIN player_web_credentials w ON w.player_id = p.id
        LEFT JOIN characters c ON c.player_id = p.id
        WHERE EXISTS (
            SELECT 1 FROM player_web_credentials actor
            WHERE actor.player_id = ? AND actor.is_admin = 1
        )
        ORDER BY p.id, c.id
    }, { Slice => {} }, $params->{player_id});

    # An authorized administrator is themselves in the result, so an empty
    # list always means the caller has no administrator privilege.
    return { ok => 0, error => 'Skynet administrator required' } unless @$rows;
    my (@accounts, @characters, %seen);
    for my $row (@$rows) {
        push @accounts, { map { $_ => $row->{$_} } qw(player_id game_username web_username is_admin) }
            unless $seen{$row->{player_id}}++;
        if (defined $row->{character_id}) {
            push @characters, {
                id => $row->{character_id}, player_id => $row->{player_id},
                name => $row->{character_name}, vo_character_id => $row->{vo_character_id},
                retired_at => $row->{retired_at},
                Skynet::Appearance::fields($row),
            };
        }
    }
    return { ok => 1, result => { accounts => \@accounts, characters => \@characters } };
}

# Explicitly link a legacy record. The administrator must know the original
# character's VO ID; a name match is not proof. Never replace a linked ID.
sub admin_link_character ($self, $params) {
    my ($id, $vo_id) = @$params{qw(character_id vo_character_id)};
    return { ok => 0, error => 'Invalid character ID' }
        unless defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]{0,14}\z/;
    return { ok => 0, error => 'Invalid VO character ID' }
        unless defined($vo_id) && !ref($vo_id) && $vo_id =~ /\A[1-9][0-9]{0,14}\z/;
    my $dbh = $self->{dbh};
    $dbh->begin_work;
    my $fail = sub ($error) {
        $dbh->rollback;
        return { ok => 0, error => $error };
    };
    my ($allowed) = $dbh->selectrow_array(q{
        SELECT 1 FROM player_web_credentials WHERE player_id = ? AND is_admin = 1
    }, undef, $params->{player_id});
    return $fail->('Skynet administrator required') unless $allowed;
    my $character = $dbh->selectrow_hashref(
        'SELECT id, vo_character_id FROM characters WHERE id = ?', undef, $id);
    return $fail->('Character not found') unless $character;
    if (defined $character->{vo_character_id}) {
        return $fail->('Character already linked to a different VO ID')
            unless $character->{vo_character_id} == $vo_id;
    }
    else {
        my ($other) = $dbh->selectrow_array(
            'SELECT id FROM characters WHERE vo_character_id = ?', undef, $vo_id);
        return $fail->('VO character ID already linked') if defined $other;
        my $changed = $dbh->do(q{
            UPDATE characters SET vo_character_id = ? WHERE id = ? AND vo_character_id IS NULL
        }, undef, $vo_id, $id);
        return $fail->('Character link could not be confirmed') unless $changed > 0;
    }
    $dbh->commit;
    return { ok => 1, result => {} };
}

# Check administrator authority before the main process pauses a character.
# The actual mutation checks authority again in its own transaction.
sub admin_character_access ($self, $params) {
    my $id = $params->{character_id};
    return { ok => 0, error => 'Invalid character ID' }
        unless defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]{0,14}\z/;
    my ($allowed) = $self->{dbh}->selectrow_array(q{
        SELECT 1 FROM player_web_credentials WHERE player_id = ? AND is_admin = 1
    }, undef, $params->{player_id});
    return { ok => 0, error => 'Skynet administrator required' } unless $allowed;
    my $character = $self->{dbh}->selectrow_hashref(
        'SELECT id, player_id, name, vo_character_id, retired_at FROM characters WHERE id = ?', undef, $id);
    return { ok => 0, error => 'Character not found' } unless $character;
    return { ok => 1, result => $character };
}

# Permanently remove just this character. Foreign keys and explicit cleanup
# remove its settings, grants, and invitations, while preserving the account
# and alliance data. The VO ID becomes available for a fresh login.
sub admin_remove_character ($self, $params) {
    my $dbh = $self->{dbh};
    $dbh->begin_work;
    my $access = $self->admin_character_access($params);
    unless ($access->{ok}) {
        $dbh->rollback;
        return $access;
    }
    my $id = $access->{result}{id};
    my ($admin) = $dbh->selectrow_array(
        'SELECT id FROM alliances WHERE admin_character_id = ?', undef, $id);
    if (defined $admin) {
        $dbh->rollback;
        return { ok => 0, error => 'Transfer alliance administration before removal' };
    }
    $dbh->do('DELETE FROM alliance_invitations WHERE character_id = ? OR invited_by = ?', undef, $id, $id);
    # The character's settings and permissions have ON DELETE CASCADE.
    $dbh->do('DELETE FROM characters WHERE id = ?', undef, $id);
    $dbh->commit;
    return { ok => 1, result => {} };
}

# Request a replacement or resend. Only website ownership can authorize it.
sub request_email ($self, $params) {
    my ($id, $password, $email, $hash) = @$params{qw(player_id web_password email email_token_hash)};
    return { ok => 0, error => 'Invalid email address' }
        unless _valid_email_request($email, $hash);
    return { ok => 0, error => 'Website authentication failed' }
        unless defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]{0,18}\z/
        && defined($password) && !ref($password) && length($password) && length($password) <= 256;
    my ($web_hash) = $self->{dbh}->selectrow_array(
        'SELECT password_hash FROM player_web_credentials WHERE player_id = ?', undef, $id,
    );
    return { ok => 0, error => 'Website authentication failed' }
        unless defined($web_hash) && argon2id_verify($web_hash, encode_utf8($password));
    # The single database worker serializes account changes.
    $self->_stage_email($id, $email, $hash);
    return { ok => 1, result => {} };
}

# Redeem a token in a single update. Superseded, expired and used links fail.
sub verify_email ($self, $params) {
    my $hash = $params->{email_token_hash};
    return { ok => 0, error => 'Invalid or expired verification link' }
        unless defined($hash) && !ref($hash) && $hash =~ /\A[0-9a-f]{64}\z/;
    my $changed = $self->{dbh}->do(q{
        UPDATE player_web_email
        SET verified_email = pending_email, pending_email = NULL,
            token_hash = NULL, expires_at = NULL,
            reset_token_hash = NULL, reset_expires_at = NULL
        WHERE token_hash = ? AND expires_at > ?
    }, undef, $hash, time);
    return { ok => 0, error => 'Invalid or expired verification link' } unless $changed > 0;
    return { ok => 1, result => {} };
}

# Only a matching website username and verified address can request a
# reset. Return the stored address privately; never send to a supplied address.
sub request_password_reset ($self, $params) {
    my ($username, $email, $hash) = @$params{qw(username email reset_token_hash)};
    my $empty = { ok => 1, result => {} };
    return $empty unless defined($username) && !ref($username)
        && $username =~ /\A[A-Za-z0-9_]{3,32}\z/
        && _valid_email_request($email, $hash);
    my $dbh = $self->{dbh};
    my $updated = $dbh->do(q{
        UPDATE player_web_email
        SET reset_token_hash = ?, reset_expires_at = ?
        WHERE player_id = (SELECT player_id FROM player_web_credentials WHERE username = ?)
          AND verified_email = ? COLLATE NOCASE
    }, undef, $hash, time + 1800, $username, $email);
    return $empty unless $updated > 0;
    my ($stored_email) = $dbh->selectrow_array(
        'SELECT verified_email FROM player_web_email WHERE reset_token_hash = ?',
        undef, $hash,
    );
    return defined($stored_email) ? { ok => 1, result => { email => $stored_email } } : $empty;
}

# Atomically replace the website password and consume the reset token.
# Cancel outstanding email changes so a compromised old website password
# cannot later be used to take over recovery through a pending address.
sub reset_password ($self, $params) {
    my ($hash, $password) = @$params{qw(reset_token_hash web_password)};
    my $invalid = { ok => 0, error => 'Invalid or expired password reset link' };
    return $invalid unless defined($hash) && !ref($hash) && $hash =~ /\A[0-9a-f]{64}\z/;
    return { ok => 0, error => 'New passwords must contain 10-256 characters' }
        unless defined($password) && !ref($password) && length($password) >= 10 && length($password) <= 256;

    my $dbh = $self->{dbh};
    my $reply = $invalid;
    $dbh->begin_work;
    my $completed = eval {
        my $account = $dbh->selectrow_hashref(q{
            SELECT w.player_id, w.password_hash AS web_hash, p.password_hash AS game_hash
            FROM player_web_email e
            JOIN player_web_credentials w ON w.player_id = e.player_id
            JOIN players p ON p.id = e.player_id
            WHERE e.reset_token_hash = ? AND e.reset_expires_at > ?
              AND e.verified_email IS NOT NULL
        }, undef, $hash, time);
        if ($account) {
            my $bytes = encode_utf8($password);
            if (argon2id_verify($account->{game_hash}, $bytes)
                || argon2id_verify($account->{web_hash}, $bytes)) {
                $reply = { ok => 0, error => 'Choose a different website password' };
            } else {
                my $new_hash = $self->_hash_password($password);
                my $id = $account->{player_id};
                my $consumed = $dbh->do(q{
                    UPDATE player_web_email
                    SET reset_token_hash = NULL, reset_expires_at = NULL,
                        pending_email = NULL, token_hash = NULL, expires_at = NULL
                    WHERE player_id = ? AND reset_token_hash = ? AND reset_expires_at > ?
                }, undef, $id, $hash, time);
                if ($consumed > 0) {
                    my $changed = $dbh->do(q{
                        UPDATE player_web_credentials SET password_hash = ?
                        WHERE player_id = ? AND password_hash = ?
                    }, undef, $new_hash, $id, $account->{web_hash});
                    die "Website credentials changed during reset\n" unless $changed > 0;
                    $reply = { ok => 1, result => { player_id => 0 + $id } };
                }
            }
        }
        if ($reply->{ok}) { $dbh->commit }
        else { $dbh->rollback }
        1;
    };
    unless ($completed) {
        eval { $dbh->rollback unless $dbh->{AutoCommit} };
        die "Website password reset failed\n";
    }
    return $reply;
}

# Change only the game credentials for a website-owned player.
# The trusted caller supplies the authenticated website player ID.
# Recheck the current website password before allowing the change.
sub change_game_credentials ($self, $params) {
    my ($id, $web_password, $username, $password) =
        @$params{qw(player_id web_password game_username game_password)};
    return { ok => 0, error => 'Invalid account credentials' }
        unless defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]{0,18}\z/
        && defined($web_password) && !ref($web_password) && length($web_password)
        && $self->_valid_credentials($username, $password);

    my $dbh = $self->{dbh};
    my ($web_hash) = $dbh->selectrow_array(
        'SELECT password_hash FROM player_web_credentials WHERE player_id = ?',
        undef, $id,
    );
    my $hash = $web_hash
        // ($self->{dummy_web_hash} //= $self->_hash_password('unknown website account'));
    my $matches = argon2id_verify($hash, encode_utf8($web_password));
    return { ok => 0, error => 'Website authentication failed' }
        unless defined($web_hash) && $matches;
    return { ok => 0, error => 'Website and game passwords must be different' }
        if encode_utf8($password) eq encode_utf8($web_password);

    # One UPDATE changes both fields or neither. Match the verified web hash
    # as well, so a concurrent website password change cannot authorize this write.
    my $game_hash = $self->_hash_password($password);
    my $updated = $dbh->do(q{
        UPDATE players SET username = ?, password_hash = ?
        WHERE id = ?
          AND NOT EXISTS (SELECT 1 FROM players WHERE username = ? AND id <> ?)
          AND EXISTS (SELECT 1 FROM player_web_credentials
                      WHERE player_id = ? AND password_hash = ?)
    }, undef, $username, $game_hash, $id, $username, $id, $id, $web_hash);
    return { ok => 0, error => 'Game credentials could not be changed; username may be in use' }
        unless $updated > 0;

    return { ok => 1, result => { player_id => 0 + $id, username => $username } };
}

# Verify game credentials and attach the current game character when supplied.
sub login ($self, $params) {
    # Choose the managed-account restriction in Perl, not via a bound
    # integer comparison: SQLite may receive DBI parameters as text.
    my $sql = 'SELECT p.id, p.username, p.password_hash FROM players p WHERE p.username = ?';
    $sql .= q{ AND EXISTS (
        SELECT 1 FROM player_web_credentials w WHERE w.player_id = p.id
    )} if $params->{managed_only};
    my $player = $self->{dbh}->selectrow_hashref($sql, undef, $params->{username});
    # Verify a dummy hash for unknown accounts as well.
    my $hash = $player ? $player->{password_hash}
        : ($self->{dummy_hash} //= $self->_hash_password('unknown development account'));
    my $matches = argon2id_verify($hash, encode_utf8($params->{password}));
    return { ok => 0, error => 'Invalid username or password' }
        unless $player && $matches;
    delete $player->{password_hash};

    my $character;
    if ($params->{require_vo_id} || exists $params->{vo_character_id}) {
        my ($name, $vo_id) = @$params{qw(character_name vo_character_id)};
        return { ok => 0, error => 'Missing game character name' }
            unless defined($name) && !ref($name) && length($name);
        return { ok => 0, error => 'Invalid VO character ID' }
            unless defined($vo_id) && !ref($vo_id) && $vo_id =~ /\A[1-9][0-9]{0,14}\z/;
        my $attached = $self->_attach_vo_character($player->{id}, $name, 0 + $vo_id,
            { Skynet::Appearance::fields($params) });
        return $attached unless $attached->{ok};
        $character = $attached->{result};
    }
    elsif (exists $params->{character_name}) {
        my $attached = $self->_attach_character($player->{id}, $params->{character_name});
        return $attached unless $attached->{ok};
        $character = $attached->{result};
    }
    return { ok => 1, result => { player => $player, character => $character } };
}

# A VO ID already assigned to a different account must never be reassigned.
# A legacy record needs an explicit administrator link, not a name match.
sub _attach_vo_character ($self, $player_id, $name, $vo_id, $appearance) {
    my $dbh = $self->{dbh};
    $dbh->begin_work;
    my $fail = sub ($error) {
        $dbh->rollback;
        return { ok => 0, error => $error };
    };
    my $existing = $dbh->selectrow_hashref(
        'SELECT id, player_id, retired_at FROM characters WHERE vo_character_id = ?', undef, $vo_id);
    my $id;
    if ($existing) {
        return $fail->('VO character ID belongs to another Skynet account')
            unless $existing->{player_id} == $player_id;
        return $fail->('Character is retired') if defined $existing->{retired_at};
        $id = $existing->{id};
        $dbh->do('UPDATE characters SET name = ? WHERE id = ?', undef, $name, $id);
    }
    else {
        my ($legacy) = $dbh->selectrow_array(q{
            SELECT id FROM characters WHERE player_id = ? AND name = ? AND vo_character_id IS NULL AND retired_at IS NULL
        }, undef, $player_id, $name);
        return $fail->('Legacy character needs administrator linking') if defined $legacy;
        $dbh->do('INSERT INTO characters (player_id, name, vo_character_id) VALUES (?, ?, ?)',
            undef, $player_id, $name, $vo_id);
        $id = $dbh->sqlite_last_insert_rowid;
    }
    # Only a successful authenticated attachment can update these fields.
    # Unknown or invalid data is omitted rather than erasing known values.
    for my $field (qw(faction_id guild_tag)) {
        next unless exists $appearance->{$field};
        $dbh->do("UPDATE characters SET $field = ? WHERE id = ?", undef, $appearance->{$field}, $id);
    }
    my $character = $self->character_select({ player_id => $player_id, character_id => $id });
    die "Could not attach VO character\n" unless $character->{ok};
    $dbh->commit;
    return $character;
}

# Name-only login is a loopback development feature. Never select a linked ID.
sub _attach_character ($self, $player_id, $name) {
    my $dbh = $self->{dbh};
    my ($linked) = $dbh->selectrow_array(q{
        SELECT id FROM characters WHERE player_id = ? AND name = ? AND vo_character_id IS NOT NULL AND retired_at IS NULL
    }, undef, $player_id, $name);
    return { ok => 0, error => 'VO character ID required' } if defined $linked;
    $dbh->do(q{
        INSERT INTO characters (player_id, name) VALUES (?, ?)
        ON CONFLICT(player_id, name) WHERE vo_character_id IS NULL AND retired_at IS NULL DO NOTHING
    }, undef, $player_id, $name);
    my $character = $dbh->selectrow_hashref(
        'SELECT c.id, c.player_id, c.name, c.alliance_id, a.admin_character_id FROM characters c LEFT JOIN alliances a ON a.id = c.alliance_id WHERE c.player_id = ? AND c.name = ? AND c.vo_character_id IS NULL AND c.retired_at IS NULL',
        undef, $player_id, $name,
    ) or die "Could not attach game character\n";
    return { ok => 1, result => $character };
}

# List character contexts for the website account without changing any game session.
# The trusted caller supplies the website session's player ID.
sub web_characters ($self, $params) {
    my $characters = $self->{dbh}->selectall_arrayref(q{
        SELECT c.id, c.name, c.vo_character_id, c.alliance_id, c.faction_id, c.guild_tag, a.name AS alliance_name,
               CASE WHEN a.id IS NULL THEN NULL
                    WHEN a.admin_character_id = c.id THEN 'administrator'
                    ELSE 'member' END AS alliance_role
        FROM characters c
        LEFT JOIN alliances a ON a.id = c.alliance_id
        WHERE c.player_id = ? AND c.retired_at IS NULL
        ORDER BY c.name, c.id
    }, { Slice => {} }, $params->{player_id});
    for my $character (@$characters) {
        delete $character->{vo_character_id} unless defined $character->{vo_character_id};
        Skynet::Appearance::clean($character);
    }
    return { ok => 1, result => { characters => $characters } };
}

# List only the characters owned by the authenticated player.
sub character_list ($self, $params) {
    my $characters = $self->{dbh}->selectall_arrayref(
        'SELECT id, player_id, name, vo_character_id, faction_id, guild_tag FROM characters WHERE player_id = ? AND retired_at IS NULL ORDER BY name, id',
        { Slice => {} }, $params->{player_id},
    );
    for my $character (@$characters) {
        delete $character->{vo_character_id} unless defined $character->{vo_character_id};
        Skynet::Appearance::clean($character);
    }
    return { ok => 1, result => { characters => $characters } };
}

# Load a character only when it belongs to the authenticated player.
sub character_select ($self, $params) {
    my $character = $self->{dbh}->selectrow_hashref(
        'SELECT c.id, c.player_id, c.name, c.vo_character_id, c.alliance_id, c.faction_id, c.guild_tag, a.admin_character_id FROM characters c LEFT JOIN alliances a ON a.id = c.alliance_id WHERE c.id = ? AND c.player_id = ? AND c.retired_at IS NULL',
        undef, $params->{character_id}, $params->{player_id},
    );
    return { ok => 0, error => 'Character not found on this account' } unless $character;
    Skynet::Appearance::clean($character);
    return { ok => 1, result => $character };
}

1;
