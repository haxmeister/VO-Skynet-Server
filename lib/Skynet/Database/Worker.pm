package Skynet::Database::Worker;

use v5.36;
use DBI;
use DBD::SQLite 1.76;
use DBD::SQLite::Constants qw(DBD_SQLITE_STRING_MODE_UNICODE_STRICT);
use Skynet::Database::Account;
use Skynet::Database::Alliance;
use Skynet::Database::Asteroid;
use Skynet::Database::Standing;
use Skynet::Database::Settings;

# Open the SQLite database and initialize its small development schema.
sub new ($class, $path) {
    die "Database must be a filesystem path\n"
        if !length($path) || $path =~ /[;\0]/ || $path eq ':memory:' || $path =~ /\Afile:/;
    my $dbh = DBI->connect("dbi:SQLite:dbname=$path", '', '', {
        RaiseError => 1, PrintError => 0, AutoCommit => 1,
        sqlite_string_mode => DBD_SQLITE_STRING_MODE_UNICODE_STRICT,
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
    elsif ($version < 1 || $version > 23) {
        die "Unsupported Skynet database version: $version\n";
    }
    # Account hashes are private, including in a migrated development database.
    for my $file ($path, "$path-wal", "$path-shm") {
        next unless -e $file;
        chmod(0600, $file) or die "Cannot protect SQLite file permissions: $!\n";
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
    if ($version < 2) {
        $dbh->begin_work;
        Skynet::Database::Account->create_schema($dbh);
        $dbh->do('PRAGMA user_version = 2');
        $dbh->commit;
    }
    if ($version < 3) {
        $dbh->begin_work;
        Skynet::Database::Alliance->create_schema($dbh);
        $dbh->do('PRAGMA user_version = 3');
        $dbh->commit;
    }
    if ($version < 4) {
        $dbh->begin_work;
        Skynet::Database::Alliance->create_permissions_schema($dbh);
        $dbh->do('PRAGMA user_version = 4');
        $dbh->commit;
    }
    if ($version < 6) {
        $dbh->begin_work;
        if ($version == 5) {
            Skynet::Database::Asteroid->migrate_v5($dbh);
        }
        else {
            Skynet::Database::Asteroid->create_schema($dbh);
        }
        $dbh->do('PRAGMA user_version = 6');
        $dbh->commit;
    }
    if ($version < 7) {
        $dbh->begin_work;
        Skynet::Database::Alliance->seed_member_permission($dbh, 'asteroid_read');
        $dbh->do('PRAGMA user_version = 7');
        $dbh->commit;
    }
    if ($version < 8) {
        $dbh->begin_work;
        Skynet::Database::Alliance->seed_member_permission($dbh, 'asteroid_write');
        $dbh->do('PRAGMA user_version = 8');
        $dbh->commit;
    }
    if ($version < 9) {
        $dbh->begin_work;
        for my $permission (qw(presence_read sighting_receive sighting_report)) {
            Skynet::Database::Alliance->seed_member_permission($dbh, $permission);
        }
        $dbh->do('PRAGMA user_version = 9');
        $dbh->commit;
    }
    if ($version < 10) {
        $dbh->begin_work;
        Skynet::Database::Standing->create_schema($dbh);
        Skynet::Database::Alliance->seed_member_permission($dbh, 'standing_read');
        $dbh->do('PRAGMA user_version = 10');
        $dbh->commit;
    }
    if ($version < 11) {
        $dbh->begin_work;
        Skynet::Database::Standing->migrate_v10($dbh);
        $dbh->do('PRAGMA user_version = 11');
        $dbh->commit;
    }
    if ($version < 12) {
        $dbh->begin_work;
        Skynet::Database::Account->create_web_schema($dbh);
        $dbh->do('PRAGMA user_version = 12');
        $dbh->commit;
    }
    if ($version < 13) {
        $dbh->begin_work;
        Skynet::Database::Account->create_email_schema($dbh);
        $dbh->do('PRAGMA user_version = 13');
        $dbh->commit;
    }
    if ($version < 14) {
        $dbh->begin_work;
        Skynet::Database::Account->create_reset_schema($dbh);
        $dbh->do('PRAGMA user_version = 14');
        $dbh->commit;
    }
    if ($version < 15) {
        $dbh->begin_work;
        Skynet::Database::Settings->create_schema($dbh);
        $dbh->do('PRAGMA user_version = 15');
        $dbh->commit;
    }
    if ($version < 16) {
        $dbh->begin_work;
        Skynet::Database::Account->create_admin_schema($dbh);
        $dbh->do('PRAGMA user_version = 16');
        $dbh->commit;
    }
    if ($version < 17) {
        $dbh->begin_work;
        Skynet::Database::Account->create_vo_identity_schema($dbh);
        $dbh->do('PRAGMA user_version = 17');
        $dbh->commit;
    }
    if ($version < 18) {
        # SQLite requires foreign keys to be disabled outside the transaction
        # when rebuilding a referenced table. Check every reference before commit.
        $dbh->do('PRAGMA foreign_keys = OFF');
        my $ok = eval {
            $dbh->begin_work;
            Skynet::Database::Account->migrate_vo_identity($dbh);
            die "Invalid character relationships after migration\n"
                if @{ $dbh->selectall_arrayref('PRAGMA foreign_key_check') };
            $dbh->do('PRAGMA user_version = 18');
            $dbh->commit;
            1;
        };
        my $error = $@;
        eval { $dbh->rollback unless $dbh->{AutoCommit} } unless $ok;
        $dbh->do('PRAGMA foreign_keys = ON');
        die $error unless $ok;
    }
    if ($version < 19) {
        $dbh->begin_work;
        Skynet::Database::Account->create_retirement_schema($dbh);
        $dbh->do('PRAGMA user_version = 19');
        $dbh->commit;
    }
    if ($version < 20) {
        # Preserve every existing ID and relationship while switching to
        # AUTOINCREMENT. Foreign keys must be disabled during the rebuild.
        $dbh->do('PRAGMA foreign_keys = OFF');
        my $ok = eval {
            $dbh->begin_work;
            Skynet::Database::Account->migrate_character_removal($dbh);
            die "Invalid character relationships after migration\n"
                if @{ $dbh->selectall_arrayref('PRAGMA foreign_key_check') };
            $dbh->do('PRAGMA user_version = 20');
            $dbh->commit;
            1;
        };
        my $error = $@;
        eval { $dbh->rollback unless $dbh->{AutoCommit} } unless $ok;
        $dbh->do('PRAGMA foreign_keys = ON');
        die $error unless $ok;
    }
    if ($version < 21) {
        $dbh->begin_work;
        Skynet::Database::Standing->migrate_v20($dbh);
        $dbh->do('PRAGMA user_version = 21');
        $dbh->commit;
    }
    if ($version < 22) {
        $dbh->begin_work;
        Skynet::Database::Account->create_appearance_schema($dbh);
        $dbh->do('PRAGMA user_version = 22');
        $dbh->commit;
    }
    if ($version < 23) {
        $dbh->begin_work;
        Skynet::Database::Alliance->create_contribution_schema($dbh);
        $dbh->do('PRAGMA user_version = 23');
        $dbh->commit;
    }
    my $alliances = Skynet::Database::Alliance->new($dbh);
    # Check that the expected row exists before reporting readiness.
    my $self = bless {
        dbh => $dbh, accounts => Skynet::Database::Account->new($dbh),
        alliances => $alliances,
        asteroids => Skynet::Database::Asteroid->new($dbh, $alliances),
        standings => Skynet::Database::Standing->new($dbh, $alliances),
        settings => Skynet::Database::Settings->new($dbh),
    }, $class;
    $self->_counter;
    $dbh->selectrow_array('SELECT id, username, password_hash FROM players LIMIT 0');
    $dbh->selectrow_array('SELECT player_id, username, password_hash, is_admin FROM player_web_credentials LIMIT 0');
    $dbh->selectrow_array('SELECT player_id, verified_email, pending_email, token_hash, expires_at, reset_token_hash, reset_expires_at FROM player_web_email LIMIT 0');
    $dbh->selectrow_array('SELECT id, player_id, name, alliance_id, vo_character_id, retired_at, faction_id, guild_tag FROM characters LIMIT 0');
    $dbh->selectrow_array('SELECT id, name, admin_character_id FROM alliances LIMIT 0');
    $dbh->selectrow_array('SELECT id, alliance_id, character_id, invited_by FROM alliance_invitations LIMIT 0');
    $dbh->selectrow_array('SELECT alliance_id, character_id, permission FROM alliance_permissions LIMIT 0');
    $dbh->selectrow_array('SELECT id, sector, object_id, alliance_id FROM asteroids LIMIT 0');
    $dbh->selectrow_array('SELECT asteroid_id, ore, percentage FROM asteroid_ores LIMIT 0');
    $dbh->selectrow_array('SELECT alliance_id, vo_character_id, name, standing, note, warranty_expires_at FROM alliance_standings LIMIT 0');
    $dbh->selectrow_array('SELECT standing_revision FROM alliances LIMIT 0');
    $dbh->selectrow_array('SELECT id, source_id, target_id, state, copied FROM alliance_asteroid_offers LIMIT 0');
    $dbh->selectrow_array('SELECT player_id, name, value FROM player_settings LIMIT 0');
    $dbh->selectrow_array('SELECT character_id, name, value FROM character_settings LIMIT 0');
    return $self;
}

# Load historical data in offline worker mode, never through an RPC.
sub import_flyboy ($self, $path) {
    return $self->{asteroids}->import_flyboy($path);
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

    # Resolve only the operations explicitly supported by each worker module.
    my %methods = (
        'settings.get' => ['settings', 'get'],
        'private.settings.set' => ['settings', 'set'],
        'standing.get' => ['standings', 'get'],
        'standing.list' => ['standings', 'list'],
        'standing.set' => ['standings', 'set'],
        'standing.remove' => ['standings', 'remove'],
        'warranty.grant' => ['standings', 'warranty_grant'],
        'warranty.revoke' => ['standings', 'warranty_revoke'],
        'asteroid.search' => ['asteroids', 'search'],
        'asteroid.summary' => ['asteroids', 'summary'],
        'asteroid.scan' => ['asteroids', 'scan'],
        # Trusted main-process operations; no corresponding game RPCs.
        'private.account.register_managed' => ['accounts', 'register_managed'],
        'private.account.login_web' => ['accounts', 'login_web'],
        'private.account.web_details' => ['accounts', 'web_details'],
        'private.admin.accounts' => ['accounts', 'admin_accounts'],
        'private.admin.link_character' => ['accounts', 'admin_link_character'],
        'private.admin.character_access' => ['accounts', 'admin_character_access'],
        'private.admin.remove_character' => ['accounts', 'admin_remove_character'],
        'private.account.web_characters' => ['accounts', 'web_characters'],
        'private.account.request_email' => ['accounts', 'request_email'],
        'private.account.verify_email' => ['accounts', 'verify_email'],
        'private.account.request_password_reset' => ['accounts', 'request_password_reset'],
        'private.account.reset_password' => ['accounts', 'reset_password'],
        'private.account.change_game_credentials' => ['accounts', 'change_game_credentials'],
        'account.register' => ['accounts', 'register'],
        'account.login' => ['accounts', 'login'],
        'account.character_list' => ['accounts', 'character_list'],
        'account.character_select' => ['accounts', 'character_select'],
        'alliance.status' => ['alliances', 'status'],
        'alliance.authorize' => ['alliances', 'authorize'],
        'alliance.sighting_access' => ['alliances', 'sighting_access'],
        'alliance.create' => ['alliances', 'create'],
        'alliance.find_character' => ['alliances', 'find_character'],
        'alliance.invite' => ['alliances', 'invite'],
        'alliance.invitations' => ['alliances', 'invitations'],
        'alliance.accept' => ['alliances', 'accept'],
        'alliance.decline' => ['alliances', 'decline'],
        'alliance.leave' => ['alliances', 'leave'],
        'alliance.remove' => ['alliances', 'remove'],
        'private.alliance.transfer' => ['alliances', 'transfer'],
        'private.alliance.disband' => ['alliances', 'disband'],
        'private.alliance.contribute_public' => ['alliances', 'contribute_public'],
        'private.alliance.contribution_list' => ['alliances', 'contribution_list'],
        'private.alliance.contribution_offer' => ['alliances', 'contribution_offer'],
        'private.alliance.contribution_accept' => ['alliances', 'contribution_accept'],
        'private.alliance.contribution_decline' => ['alliances', 'contribution_decline'],
        'private.alliance.contribution_cancel' => ['alliances', 'contribution_cancel'],
        'alliance.permission_grant' => ['alliances', 'permission_grant'],
        'alliance.permission_revoke' => ['alliances', 'permission_revoke'],
    );
    if (my $handler = $methods{$operation}) {
        my ($module, $method) = @$handler;
        my $reply = eval { $self->{$module}->$method($params) };
        unless ($reply) {
            eval { $self->{dbh}->rollback unless $self->{dbh}{AutoCommit} };
            # Do not log credentials or query parameters.
            warn "Database operation failed\n";
            return { id => $id, ok => 0, error => 'Database operation failed' };
        }
        return { id => $id, %$reply };
    }

    return { id => $id, ok => 0, error => 'Unknown operation' };
}

# Disconnect from SQLite after the last request has finished.
sub close ($self) {
    $self->{dbh}->disconnect;
}

1;
