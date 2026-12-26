package Skynet::Database::Account;

use v5.36;
use Crypt::Argon2 0.010 qw(argon2id_pass argon2id_verify);
use Encode qw(encode_utf8);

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

# Create a unique account with a salted password hash.
sub register ($self, $params) {
    my $dbh = $self->{dbh};
    my $hash = $self->_hash_password($params->{password});
    my $inserted = $dbh->do(q{
        INSERT INTO players (username, password_hash) VALUES (?, ?)
        ON CONFLICT(username) DO NOTHING
    }, undef, $params->{username}, $hash);
    return { ok => 0, error => 'Username already in use' } unless $inserted > 0;
    return { ok => 1, result => {} };
}

# Verify account credentials and return only the authenticated identity.
sub login ($self, $params) {
    my $player = $self->{dbh}->selectrow_hashref(
        'SELECT id, username, password_hash FROM players WHERE username = ?',
        undef, $params->{username},
    );
    # Verify a dummy hash for unknown accounts as well.
    my $hash = $player ? $player->{password_hash}
        : ($self->{dummy_hash} //= $self->_hash_password('unknown development account'));
    my $matches = argon2id_verify($hash, encode_utf8($params->{password}));
    return { ok => 0, error => 'Invalid username or password' }
        unless $player && $matches;
    delete $player->{password_hash};
    return { ok => 1, result => $player };
}

# Add a development character to the authenticated player's account.
sub character_create ($self, $params) {
    my $dbh = $self->{dbh};
    my $inserted = $dbh->do(q{
        INSERT INTO characters (player_id, name) VALUES (?, ?)
        ON CONFLICT(player_id, name) DO NOTHING
    }, undef, $params->{player_id}, $params->{name});
    return { ok => 0, error => 'Character already exists on this account' }
        unless $inserted > 0;
    return { ok => 1, result => {
        id => 0 + $dbh->sqlite_last_insert_rowid,
        player_id => $params->{player_id}, name => $params->{name},
    } };
}

# List only the characters owned by the authenticated player.
sub character_list ($self, $params) {
    my $characters = $self->{dbh}->selectall_arrayref(
        'SELECT id, player_id, name FROM characters WHERE player_id = ? ORDER BY name, id',
        { Slice => {} }, $params->{player_id},
    );
    return { ok => 1, result => { characters => $characters } };
}

# Load a character only when it belongs to the authenticated player.
sub character_select ($self, $params) {
    my $character = $self->{dbh}->selectrow_hashref(
        'SELECT id, player_id, name FROM characters WHERE id = ? AND player_id = ?',
        undef, $params->{character_id}, $params->{player_id},
    );
    return { ok => 0, error => 'Character not found on this account' } unless $character;
    return { ok => 1, result => $character };
}

1;
