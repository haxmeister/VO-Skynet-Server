package Skynet::Server;

use v5.36;

our $VERSION = '0.001';

use Carp qw(croak);
use POSIX qw(SIGINT SIGTERM);
use Scalar::Util qw(weaken);

use Linux::Event 0.122;
use Linux::Event::Loop;
use Linux::Event::IO::Sock::Listener;
use Linux::Event::Kernel::Signal;
use Skynet::Connection;
use Skynet::Database;
use Skynet::Web::Accounts;
use Skynet::Mail;
use Skynet::Web::HTTP;
use Skynet::RPC;
use Skynet::RPC::System;
use Skynet::RPC::Account;
use Skynet::RPC::Alliance;
use Skynet::RPC::Chat;
use Skynet::RPC::Asteroid;
use Skynet::RPC::Presence;
use Skynet::RPC::Sighting;
use Skynet::RPC::Standing;
use Skynet::RPC::Warranty;
use Skynet::RPC::Settings;
use Skynet::Sector;
use Skynet::Presence;

# Create a server with its own loop, connection registry, and RPC router.
sub new ($class, %option) {
    my $host = delete($option{host}) // '127.0.0.1';
    my $port = delete($option{port}) // 6736;
    my $worker = delete($option{worker}) // "bin/skynet-db-worker";
    my $database_path = delete($option{database_path}) // 'skynet.sqlite3';
    my $web_port = delete $option{web_port};
    my $web_origin = delete $option{web_origin};
    my $mail_command = delete $option{mail_command};
    croak 'web_port must be an integer from 0 to 65535'
        if defined($web_port) && (ref($web_port) || $web_port !~ /\A[0-9]{1,5}\z/ || $web_port > 65535);
    croak 'mail_command requires web_port' if defined($mail_command) && !defined($web_port);
    croak 'web_origin requires web_port' if defined($web_origin) && !defined($web_port);
    $web_origin //= 'https://skynet.intergalactic-trade.org' if defined $web_port;
    croak 'database_path must be a nonempty string'
        if ref($database_path) || !length($database_path);
    croak 'host must be a nonempty string'
        if ref($host) || !length($host);
    croak 'port must be an integer from 0 to 65535'
        if ref($port) || $port !~ /\A[0-9]{1,5}\z/ || $port > 65535;
    croak 'Unknown options: ' . join(', ', sort keys %option) if %option;

    my $self = bless {
        host        => $host,
        port        => $port,
        loop        => Linux::Event::Loop->new,
        listener    => undef,
        connections => {},
        membership_pending => {},
        sighting_access_pending => {},
        character_removal_pending => {},
        credential_change_pending => {},
        next_id     => 0,
        location_sequence => 0,
        worker       => $worker,
        database_path => $database_path,
        database     => undef,
        web_port_option => $web_port,
        web_origin => $web_origin,
    }, $class;
    $self->{presence} = Skynet::Presence->new(server => $self);
    $self->{rpc} = Skynet::RPC->new(
        system => Skynet::RPC::System->new(server => $self),
        account => Skynet::RPC::Account->new(server => $self),
        alliance => Skynet::RPC::Alliance->new(server => $self),
        chat => Skynet::RPC::Chat->new(server => $self),
        asteroid => Skynet::RPC::Asteroid->new(server => $self),
        presence => Skynet::RPC::Presence->new(server => $self),
        sighting => Skynet::RPC::Sighting->new(server => $self),
        standing => Skynet::RPC::Standing->new(server => $self),
        warranty => Skynet::RPC::Warranty->new(server => $self),
        settings => Skynet::RPC::Settings->new(server => $self),
    );
    if (defined $web_port) {
        $self->{mail} = Skynet::Mail->new(
            loop => $self->loop, website => "$web_origin/",
            (defined($mail_command) ? (command => $mail_command) : ()),
        );
    }
    $self->{web_accounts} = Skynet::Web::Accounts->new(
        server => $self, mail => $self->{mail},
        (defined($web_origin) ? (website => "$web_origin/") : ()),
    );
    return $self;
}

# Return the event loop.
sub loop ($self) { $self->{loop} }

# Live presence subscriptions use the existing connection registry.
sub presence ($self) { $self->{presence} }
sub _presence_connections ($self) { values %{ $self->{connections} } }

# Sighting grants are independent of presence-read grants. A watch only
# identifies a client that needs its cached access and observations cleared.
sub sighting_access_pending ($self, $client) {
    my $character = $client->character or return 0;
    return exists $self->{sighting_access_pending}{$character->id};
}

sub invalidate_sighting_access ($self, $field, $id, $retry) {
    for my $client (values %{ $self->{connections} }) {
        next if $client->is_closed || !$client->data->{sighting_watch};
        my $identity = $field eq 'player' ? $client->player : $client->character;
        next unless $identity && $identity->id == $id;
        # Replace the token so an older worker reply cannot restore access.
        $client->data->{sighting_watch} = {};
        my $again = $retry && !$self->sighting_access_pending($client);
        eval { $client->send_message({ action => 'sighting.invalidated', retry => $again ? 1 : 0 }); 1 }
            or $client->close;
    }
}

sub begin_sighting_access_change ($self, $id, $alliance) {
    return 0 if exists $self->{sighting_access_pending}{$id};
    $self->{sighting_access_pending}{$id} = $alliance;
    $self->invalidate_sighting_access('character', $id, 0);
    return 1;
}

sub finish_sighting_access_change ($self, $id) {
    return unless defined delete $self->{sighting_access_pending}{$id};
    $self->invalidate_sighting_access('character', $id, 1);
}

# Return the asynchronous database interface while the server is running.
sub database ($self) { $self->{database} }

# Return the private account backend for the future website.
sub web_accounts ($self) { $self->{web_accounts} }

# Return the optional loopback web listener's actual port.
sub web_port ($self) { $self->{http_server} ? $self->{http_server}->port : undef }

# Start the HTTP service only when explicitly enabled. It shares our event
# loop and account backend, but is never exposed on the game port.
sub _start_web ($self) {
    return unless defined $self->{web_port_option};
    require Linux::Event::HTTP::Server;
    Linux::Event::HTTP::Server->VERSION('0.005');
    my $adapter = Skynet::Web::HTTP->new(accounts => $self->web_accounts, origin => $self->{web_origin});
    $self->{http_adapter} = $adapter;
    $self->{http_server} = Linux::Event::HTTP::Server->new(
        loop => $self->loop, host => '127.0.0.1', port => $self->{web_port_option},
        http1 => { max_buffered_body_bytes => Skynet::Web::HTTP::MAX_BODY,
            max_head_size => 8192, max_headers => 32 },
        on_request => sub ($tx, $req) { $adapter->handle($tx, $req) },
        on_error => sub ($tx, $error, @details) { warn "Account HTTP transaction failed\n" },
    );
}

# Stop accepting HTTP requests and let the server retire its accepted sockets.
# Called outside event dispatch, before shutting down the database worker.
sub _stop_web ($self) {
    my $adapter = delete $self->{http_adapter};
    $adapter->stop if $adapter;
    my $http = delete $self->{http_server} or return;
    my $done;
    $http->shutdown(grace => 0.05, on_complete => sub ($server) { $done = 1 });
    $self->loop->run_once(20) until $done;
}

# Permit development registration and diagnostics only on a loopback listener.
sub development_accounts ($self) {
    return $self->{host} eq '127.0.0.1' || $self->{host} eq '::1';
}

# Return the actual listening port, if the listener is active.
sub port ($self) {
    return $self->{listener} ? $self->{listener}->port : undef;
}

# Find an active connection by its assigned ID.
sub connection ($self, $id) {
    return $self->{connections}{$id};
}

# Count the connections currently registered.
sub connection_count ($self) {
    return scalar keys %{ $self->{connections} };
}

# Report whether a trusted website credential change is still in flight.
sub credential_change_pending ($self, $id) {
    return !!$self->{credential_change_pending}{$id};
}

# End every connection using this player's game credentials.
sub _revoke_game_sessions ($self, $id) {
    for my $client (values %{ $self->{connections} }) {
        next if $client->is_closed;
        my $player = $client->player or next;
        next unless $player->id == $id;
        $client->close;
    }
}

# Private entry point for the future HTTPS account service.
# The player ID must come from a trusted, authenticated website session.
# The worker verifies the current website password again.
sub change_game_credentials ($self, $params, $callback) {
    croak 'callback must be a code reference' unless ref($callback) eq 'CODE';
    croak 'params must be a hash reference' unless ref($params) eq 'HASH';
    my $id = $params->{player_id};
    unless (defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]{0,18}\z/) {
        $callback->({ ok => 0, error => 'Invalid player ID' });
        return;
    }
    my ($web_password, $username, $password) =
        @$params{qw(web_password game_username game_password)};
    unless (defined($web_password) && !ref($web_password) && length($web_password)
        && defined($username) && !ref($username) && $username =~ /\A[A-Za-z0-9_]{3,32}\z/
        && defined($password) && !ref($password) && length($password)) {
        $callback->({ ok => 0, error => 'Invalid account credentials' });
        return;
    }
    unless ($self->database) {
        $callback->({ ok => 0, error => 'Database unavailable' });
        return;
    }
    if ($self->credential_change_pending($id)) {
        $callback->({ ok => 0, error => 'Credential change already pending' });
        return;
    }

    $self->{credential_change_pending}{$id} = 1;
    $self->presence->invalidate_player($id, 0);
    $self->invalidate_sighting_access('player', $id, 0);
    $self->presence->refresh;
    my $server = $self;
    weaken($server);
    # Retain a settlement callback even if the website request times out.
    # The worker processes requests in order. Any old login reply has been
    # handled before a confirmed change arrives; subsequent logins use the
    # new credentials. On an uncertain outcome, fail closed.
    return $self->database->request('private.account.change_game_credentials', {
        player_id => $id, web_password => $web_password,
        game_username => $username, game_password => $password,
    }, $callback, sub ($reply, $confirmed) {
        return unless $server;
        $server->_revoke_game_sessions($id) if !$confirmed || $reply->{ok};
        delete $server->{credential_change_pending}{$id};
        $server->presence->invalidate_player($id, 1);
        $server->invalidate_sighting_access('player', $id, 1);
        $server->presence->refresh;
    });
}

# A character removal is authorized by the web service before pausing
# sessions; the worker checks the administrator role again at commit time.
sub character_removal_pending ($self, $id) {
    return !!$self->{character_removal_pending}{$id};
}

sub remove_character ($self, $params, $callback) {
    my $id = $params->{character_id};
    return $callback->({ ok => 0, error => 'Database unavailable' }) unless $self->database;
    return $callback->({ ok => 0, error => 'Membership change pending' })
        unless $self->begin_membership_change($id);
    $self->{character_removal_pending}{$id} = 1;
    my $server = $self;
    weaken($server);
    return $self->database->request('private.admin.remove_character', $params, $callback, sub ($reply, $confirmed) {
        return unless $server;
        # All earlier login/selection replies have been processed before this
        # settlement. Later logins create a fresh record with a different ID.
        # Close sessions on uncertain writes as well, even after HTTP timeout.
        if (!$confirmed || $reply->{ok}) {
            for my $client (values %{ $server->{connections} }) {
                next if $client->is_closed;
                my $character = $client->character or next;
                $client->close if $character->id == $id;
            }
        }
        delete $server->{character_removal_pending}{$id};
        delete $server->{membership_pending}{$id};
        $server->presence->invalidate_character($id, 1);
        $server->invalidate_sighting_access('character', $id, 1);
        $server->presence->refresh;
    });
}

# Find a live character by ID when checking an affected membership.
sub active_character ($self, $id) {
    for my $client (values %{ $self->{connections} }) {
        my $character = $client->character or next;
        return $character if $character->id == $id;
    }
    return;
}

# Return a confirmed alliance ID only when no membership change is in flight.
sub alliance_id ($self, $client) {
    my $player = $client->player or return;
    return if $self->credential_change_pending($player->id);
    my $character = $client->character or return;
    return if $self->{membership_pending}{ $character->id };
    return $character->alliance_id;
}

# Pause alliance delivery to a character while the worker changes membership.
# Only one membership mutation for the same character may be in flight.
sub begin_membership_change ($self, $id, @others) {
    return 0 if grep { $self->{membership_pending}{$_} } ($id, @others);
    $self->{membership_pending}{$_} = 1 for ($id, @others);
    $self->presence->invalidate_character($_, 0) for ($id, @others);
    $self->invalidate_sighting_access('character', $_, 0) for ($id, @others);
    $self->presence->refresh;
    return 1;
}

# Apply a membership result to every connection selecting the affected character.
# An uncertain write invalidates membership instead of retaining stale authority.
sub finish_membership_change ($self, $id, $reply, $confirmed, $alliance = undef) {
    if (!$confirmed || $reply->{ok}) {
        for my $client (values %{ $self->{connections} }) {
            my $character = $client->character or next;
            next unless $character->id == $id;
            $character->set_membership($alliance, $confirmed);
        }
    }
    delete $self->{membership_pending}{$id};
    $self->invalidate_standing_access($id);
    $self->presence->invalidate_character($id, 1);
    $self->invalidate_sighting_access('character', $id, 1);
    $self->presence->refresh;
}

# Tell sessions using the standing API to discard cached data and refresh their grants.
sub invalidate_standing_access ($self, $id) {
    for my $client (values %{ $self->{connections} }) {
        next if $client->is_closed || !$client->data->{standing_watch};
        my $character = $client->character or next;
        next unless $character->id == $id;
        eval { $client->send_message({ action => 'standing.invalidated' }); 1 } or $client->close;
    }
}

# Keep the last reported in-game sector on its owning connection, not in SQLite.
sub record_location ($self, $client, $sector, $faction = undef) {
    $client->data->{location} = {
        sector => $sector, sector_faction_id => $faction, updated_at => time, sequence => ++$self->{location_sequence},
    };
    $self->presence->refresh;
}

# Read online game characters in one confirmed alliance, collapsing duplicate sessions.
sub alliance_presence ($self, $alliance) {
    my %seen;
    for my $client (values %{ $self->{connections} }) {
        next if $client->is_closed || !$client->authenticated || !$client->data->{game_session};
        my $character = $client->character or next;
        my $id = $self->alliance_id($client);
        next unless defined($id) && $id == $alliance;
        my $location = $client->data->{location} // {};
        my $sequence = $location->{sequence} // 0;
        my $old = $seen{$character->id};
        next if $old && $old->{sequence} >= $sequence;
        my $sector = $location->{sector};
        my $system = defined($sector) ? int(($sector - 1) / Skynet::Sector::SECTORS_PER_SYSTEM()) + 1 : undef;
        $seen{$character->id} = {
            %{ $character->display_identity },
            sector => $sector, updated_at => $location->{updated_at}, sequence => $sequence,
            (defined($sector) && defined($location->{sector_faction_id})
                ? (sector_faction_id => $location->{sector_faction_id}) : ()),
            (defined($sector) ? (sector_name => Skynet::Sector::label($sector),
                system_id => $system, system_name => Skynet::Sector::system_name($system) // "System $system") : ()),
        };
    }
    my @rows = sort { lc($a->{name}) cmp lc($b->{name}) || $a->{id} <=> $b->{id} } values %seen;
    delete $_->{sequence} for @rows;
    return \@rows;
}

# Send one message to authenticated connections matching every supplied filter.
# Only confirmed membership may satisfy an alliance filter.
sub broadcast ($self, $message, %filter) {
    for my $name (qw(player_id character_id alliance)) {
        next unless exists $filter{$name};
        my $id = $filter{$name};
        croak "Broadcast filter $name requires an ID"
            unless defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]*\z/;
    }
    my $restricted = exists $filter{character_ids};
    my %recipients;
    if ($restricted) {
        my $ids = delete $filter{character_ids};
        croak 'Broadcast character_ids requires an array of IDs' unless ref($ids) eq 'ARRAY';
        for my $id (@$ids) {
            croak 'Invalid broadcast recipient ID' unless defined($id) && !ref($id) && $id =~ /\A[1-9][0-9]*\z/;
            $recipients{$id} = 1;
        }
    }
    my $require_character = delete $filter{require_character};
    my $player_id = delete $filter{player_id};
    my $character_id = delete $filter{character_id};
    my $alliance_filter = exists $filter{alliance};
    my $alliance_id = delete $filter{alliance};
    croak 'Unknown broadcast filters: ' . join(', ', sort keys %filter) if %filter;

    my $delivered = 0;
    for my $client (values %{ $self->{connections} }) {
        next if $client->is_closed || !$client->authenticated;
        next if $self->credential_change_pending($client->player->id);
        next if defined($player_id) && $client->player->id != $player_id;
        my $character = $client->character;
        next if $character && $self->character_removal_pending($character->id);
        next if ($require_character || defined($character_id) || $alliance_filter || $restricted) && !$character;
        next if $restricted && !$recipients{$character->id};
        next if ($message->{action} // '') eq 'sighting.reported' && $self->sighting_access_pending($client);
        next if defined($character_id) && $character->id != $character_id;
        if ($alliance_filter) {
            my $current = $self->alliance_id($client);
            next unless defined($current) && $current == $alliance_id;
        }
        # A failed recipient must not close the sending connection.
        my $sent = eval { $client->send_message($message); 1 };
        if ($sent) { ++$delivered }
        else { $client->close }
    }
    return $delivered;
}

# Start the database worker, verify readiness, and then start listening.
sub start ($self) {
    return $self->port if $self->{listener};

    # The listener and each Stream may outlive their callbacks' caller.
    # Do not let these callbacks keep the owning server alive.
    my $server = $self;
    weaken($server);

    my $started = eval {
        $self->{database} = Skynet::Database->new(
            loop => $self->loop,
            command => [$^X, $self->{worker}, '--database', $self->{database_path}],
        );

        # Wait for SQLite initialization before accepting network clients.
        # This is startup only; RPC requests never wait on the event loop.
        my $ready;
        $self->database->request('system.ping', {}, sub ($reply) { $ready = $reply });
        $self->loop->run_once(50) until $ready;
        die "Database startup failed: $ready->{error}\n" unless $ready->{ok};

        $self->{listener} = Linux::Event::IO::Sock::Listener->new(
            loop => $self->loop,
            host => $self->{host},
            port => $self->{port},
            stream => {
                class => 'Skynet::Connection',
                on_close => sub ($client) {
                    # Remove the Stream from the active registry.
                    $server->_disconnected($client) if $server;
                },
            },
            on_accept => sub ($listener, $client) {
                # Register a new Stream, or close it if the server is gone.
                if ($server) {
                    $server->_connected($client);
                }
                else {
                    $client->close;
                }
            },
            on_error => sub ($listener, $error) {
                # Report listener failures without printing message payloads.
                warn "Listener error: $error\n";
            },
        );
        $self->_start_web;
        1;
    };
    unless ($started) {
        my $error = $@;
        $self->stop;
        die $error;
    }

    say "Database worker started (PID " . $self->database->pid . ")";
    say "Listening on $self->{host} port " . $self->port;
    say "Account HTTP listening on 127.0.0.1 port " . $self->web_port if defined $self->web_port;
    return $self->port;
}

# Assign a new ID and fresh application state to an accepted connection.
sub _connected ($self, $client) {
    my $id = ++$self->{next_id};

    $client->data({
        id     => $id,
        player => undef,
        character => undef,
        identity_sequence => 0,
        rpc    => $self->{rpc},
    });

    $self->{connections}{$id} = $client;
    say "Connection $id opened";
}

# Remove a closed connection and release its RPC reference.
sub _disconnected ($self, $client) {
    my $id = $client->id;
    return unless defined($id);
    return unless delete $self->{connections}{$id};
    delete $client->data->{rpc};
    delete $client->data->{identity_pending};
    delete $client->data->{game_session};
    delete $client->data->{location};
    delete $client->data->{presence_watch};
    delete $client->data->{sighting_watch};
    $client->data->{player} = undef;
    $client->data->{character} = undef;
    $self->presence->refresh;
    say "Connection $id closed";
}

# Close the listener and all active connections, then stop the event loop.
sub stop ($self) {
    my $listener = delete $self->{listener};
    $listener->close if $listener;
    $self->_stop_web;
    $self->web_accounts->clear_sessions;

    # Take a list first: closing a Stream removes it from the registry.
    for my $client (values %{ $self->{connections} }) {
        $client->close;
    }

    if (my $database = delete $self->{database}) {
        $database->shutdown;
    }
    $self->{mail}->cancel_pending if $self->{mail};
    $self->{membership_pending} = {};
    $self->{character_removal_pending} = {};
    $self->{credential_change_pending} = {};
    $self->loop->stop;
    return;
}

# Run in the foreground and handle SIGINT and SIGTERM cleanly.
sub run ($self) {
    my $server = $self;
    weaken($server);

    my $stopping = 0;
    my $signal = Linux::Event::Kernel::Signal->new(
        loop    => $self->loop,
        signals => [SIGINT, SIGTERM],
        on_signal => sub ($signal, $number, $count) {
            # Leave socket cleanup to run() after the event loop stops.
            $stopping = 1;
            $server->loop->stop if $server;
        },
    );

    my $ok = eval {
        $self->start;
        $self->loop->run unless $stopping;
        1;
    };
    my $error = $@;

    $self->stop;
    $signal->cancel;
    die $error unless $ok;

    say "Server stopped";
    return;
}

1;

__END__

=head1 NAME

Skynet::Server - The Skynet TCP server

=head1 SYNOPSIS

  use Skynet::Server;

  my $server = Skynet::Server->new(
      host => '127.0.0.1',
      port => 6736,
  );

  $server->run;

=head1 DESCRIPTION

The server owns the event loop, listener, active connections, and database worker. It runs in
the foreground. Incoming JSON messages are dispatched to RPC handlers.

=head1 METHODS

=head2 new

Creates a server. The default address is C<127.0.0.1> and the default port is
C<6736>. Pass C<port =E<gt> 0> to let the kernel choose a free port.
The default SQLite file is C<skynet.sqlite3>; set C<database_path> to change it.

=head2 start

Starts the database worker and waits for it to be ready. Then starts
listening and returns the bound port.

=head2 loop

Returns the Linux::Event loop.

=head2 port

Returns the bound port while listening, or undef otherwise.

=head2 connection($id)

Returns the active connection with this ID, or undef if it is not present.

=head2 connection_count

Returns the number of active connections.

=head2 run

Runs the server in the foreground. SIGINT or SIGTERM stops the loop and closes
the listener, every accepted connection, and the database worker.

=head2 stop

Closes the listener and all active connections, then stops the loop. It is
safe to call more than once.

=cut
