package Skynet::Database::Settings;

use v5.36;
use Skynet::Settings;

sub new ($class, $dbh) { bless { dbh => $dbh }, $class }

# Store preferences only when saved. Existing accounts and characters need no seed rows.
sub create_schema ($class, $dbh) {
    $dbh->do(q{
        CREATE TABLE player_settings (
            player_id INTEGER NOT NULL REFERENCES players(id) ON DELETE CASCADE,
            name TEXT NOT NULL,
            value INTEGER NOT NULL CHECK(value IN (0, 1)),
            PRIMARY KEY (player_id, name)
        )
    });
    $dbh->do(q{
        CREATE TABLE character_settings (
            character_id INTEGER NOT NULL REFERENCES characters(id) ON DELETE CASCADE,
            name TEXT NOT NULL,
            value INTEGER NOT NULL CHECK(value IN (0, 1)),
            PRIMARY KEY (character_id, name)
        )
    });
}

sub _error ($message) { return { ok => 0, error => $message } }

# Never allow a client-selected character ID to cross the account boundary.
sub _identity_error ($self, $p) {
    my $dbh = $self->{dbh};
    my ($player) = $dbh->selectrow_array('SELECT id FROM players WHERE id = ?', undef, $p->{player_id});
    return 'Player not found' unless defined $player;
    if (exists $p->{character_id}) {
        my $id = $p->{character_id};
        return 'Invalid character ID'
            unless defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]{0,14}\z/;
        my ($character) = $dbh->selectrow_array(
            'SELECT id FROM characters WHERE id = ? AND player_id = ? AND retired_at IS NULL', undef, $id, $player);
        return 'Character not found on this account' unless defined $character;
    }
    return;
}

sub _read ($self, $scope, $id) {
    my $settings = Skynet::Settings::defaults($scope);
    my $sql = $scope eq 'account'
        ? 'SELECT name, value FROM player_settings WHERE player_id = ?'
        : 'SELECT name, value FROM character_settings WHERE character_id = ?';
    for my $row (@{ $self->{dbh}->selectall_arrayref($sql, { Slice => {} }, $id) }) {
        $settings->{ $row->{name} } = 0 + $row->{value} if exists $settings->{ $row->{name} };
    }
    return $settings;
}

# Account-only reads work before a player links a game character.
sub get ($self, $p) {
    my $error = $self->_identity_error($p);
    return _error($error) if defined $error;
    my $id = $p->{character_id};
    return { ok => 1, result => {
        character_id => defined($id) ? 0 + $id : undef,
        account => $self->_read('account', $p->{player_id}),
        character => defined($id) ? $self->_read('character', $id) : undef,
    } };
}

# Only the private website operation may write a setting. Save just one key
# so simultaneous edits to different preferences cannot overwrite each other.
sub set ($self, $p) {
    my $scope = exists($p->{character_id}) ? 'character' : 'account';
    my ($value, $error) = Skynet::Settings::normalize($scope, $p->{name}, $p->{value});
    return _error($error) if defined $error;
    my $dbh = $self->{dbh};
    $dbh->begin_work;
    $error = $self->_identity_error($p);
    if (defined $error) {
        $dbh->rollback;
        return _error($error);
    }
    my ($sql, $id) = $scope eq 'account'
        ? (q{INSERT INTO player_settings (player_id, name, value) VALUES (?, ?, ?)
             ON CONFLICT(player_id, name) DO UPDATE SET value = excluded.value}, $p->{player_id})
        : (q{INSERT INTO character_settings (character_id, name, value) VALUES (?, ?, ?)
             ON CONFLICT(character_id, name) DO UPDATE SET value = excluded.value}, $p->{character_id});
    $dbh->do($sql, undef, $id, $p->{name}, $value);
    $dbh->commit;
    return { ok => 1, result => {} };
}

1;
