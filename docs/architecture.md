# Skynet Server Architecture

This document records the agreed design for the new Skynet server. It is a guide for development, not a description of features that have already been built. Update it when we agree to change the design.

## Goals

- Rebuild Skynet using Perl and Linux::Event.
- Bring the old Flyboy services into Skynet.
- Offer one service that the Vendetta Online community can use.
- Keep the code small, clear, and easy to test.
- Build for an expected load of fewer than 100 simultaneous users. Add complexity only when testing shows a need.
- Use the `Skynet::` module namespace.
- Keep documentation readable and use small, reviewable development steps.

The initial target is Linux. The proposed minimum versions are Perl 5.36 and Linux::Event 0.122; confirm the actual requirements against the features we use.

## Alliances and asteroid data

An **alliance** is a Skynet group. It is independent of an in-game guild.

Anyone can use Skynet. A character can create an alliance and becomes its administrator. Each character may belong to one alliance at a time, or none. Characters owned by the same player may belong to different alliances. Alliance membership and permissions belong to the character, not the player's account. An administrator can manage members, roles, and permissions, and can delegate those powers to others. Invitations require acceptance by the invited user. Guild affiliation in the game does not grant permissions in Skynet.

Regular alliance members can submit asteroid scans, search their alliance's asteroid data, use alliance chat, view alliance presence, and report and receive sightings by default. Alliance administrators can change these permissions.

Keep invitation, removal, role assignment, and role management permissions separate. Prevent users from granting themselves unauthorized powers. Server administration is separate from alliance administration.

The first membership milestone permits administrator invitations and removal,
recipient acceptance or decline, and regular member departure. The
administrator must transfer administration or explicitly disband the alliance
if they are its only member.
Store one nullable alliance ID on the character row, the administrator
character ID on the alliance row, and invitations in their own table.
Joining clears the recipient's remaining invitations. Check membership
and administration in the worker for each operation; this avoids stale
authorization across connections. The main process now keeps confirmed membership for live alliance chat.
Membership changes pause private delivery to the affected character until
the worker confirms the outcome. Additional live permission state can be
added when a feature needs it.
The implemented named permissions are `invite`, `asteroid_read`,
`asteroid_write`, `presence_read`, `sighting_report`,
`sighting_receive`, `standing_read`, `standing_write` and `warranty_write`. Store grants in
`alliance_permissions`, scoped to an alliance and a character, rather than
adding a database column per permission. The administrator has all
implemented permissions and may grant or revoke supported permissions for another
member of the same alliance. A delegated member cannot grant permissions
or remove members. The worker checks grants on every invitation. Clear
grants when membership ends. Invitations already issued remain valid
after revocation. Asteroid reading and writing are granted to regular
members by default. The worker checks reading on each search or summary
and writing before changing alliance-owned data. Public updates are not
subject to alliance permission grants.

The Flyboy backup seeds the ordinary **public** asteroid data, with credit
to ITO and the original contributors. It does not remain a separate or
protected dataset. Asteroid compositions may change in the game.

Use these rules when accepting scans:

- If the asteroid already has a public record, any authenticated game
  session can update that public record, regardless of alliance membership
  or grants.
- If there is no public record, an alliance member can update or create a
  record for that alliance with the `asteroid_write` permission. Without
  the grant, reject the scan rather than storing it publicly.
- If another alliance independently discovers the same asteroid, it can
  have its own private record. Do not reveal or change another alliance's
  data.
- If the scanning character has no alliance, a new discovery is public.
- A valid new scan updates the existing record's composition, rather than
  creating another record or retaining outdated ore values. Do not replace
  valid data with an empty or invalid scan. The game client must submit only
  complete, successful scans. The server validates the ore names and
  percentages but cannot independently detect a plausible partial scan.
  It does not normalize percentages to total 100. The server determines
  the scope from trusted membership and existing public records, not from
  a client-supplied alliance ID.
- The worker checks membership, chooses the record and replaces its ore
  rows in one transaction. If membership has changed since dispatch,
  reject the scan rather than risk writing to the wrong scope.
- Scans require a game login (an authenticated connection with the current
  character name supplied at login). This is a development distinction,
  not proof that a scan came from VO. There is no desktop submission
  form; integration tests submit simulated scans to disposable databases.

Public queries show public records only by default. The optional
`scope: "visible"` includes the selected character's own alliance records
only with `asteroid_read`. Never trust alliance IDs supplied by clients.
Prefer the public record if the same asteroid is also known privately.
Use the same visibility filter for individual searches, grouped searches,
and ore summaries. Discard private replies if the connection's identity
or membership changes during the worker request. Alliance administrators
can copy missing private scans to the public collection or offer them to
a different alliance. Only that alliance's
current administrator can accept the offer. Offers survive a restart and
copy the current private collection at acceptance. Existing public and
destination records win; no records are overwritten. A change of source
administrator cancels pending outgoing offers.
The last administrator may disband after settling pending offers. They may
publish missing scans or discard the remaining private collection. The
worker does the copy and cleanup in one transaction, deletes only that
alliance's private data and clears the character's membership. Public
scans and earlier accepted contributions remain.

Collect scans automatically when the game API permits it. Preserve the
original Flyboy backup during migration. Verify the imported data before
using it. Do not put the raw database backup, credentials, or private
alliance data in this public repository.

The original backup has been reviewed and converted into a separate,
verified SQLite staging file. See [historical Flyboy data](flyboy-data.md)
and the [offline conversion tool](../tools/flyboy-import/README.md).
The staging file is not the live Skynet database. Import it using the
worker's offline `--import-flyboy` mode with the server stopped, before
other public data is added.

Schema version 6 has ordinary `asteroids` and `asteroid_ores` tables.
An asteroid record is identified by sector, object ID, and scope. A NULL
`alliance_id` means public; a non-NULL value means alliance-owned. Each
recorded ore percentage gets its own row; missing percentages have no
ore row. Asteroids with no recorded ore are retained. The ore search index
supports sorting by percentage. Version 5 imports are automatically moved
into the public scope, preserving all data. Public searches need no login
and return up to 50 results per page. Location searches accept an entire system such as `Odia` or a sector such
as `Odia M-14` or a numeric sector ID. A system search uses the inclusive
range of 256 sector IDs. The database and wire results still use numeric
IDs; the desktop client displays game map locations. The search API also
supports grouping by system or sector before pagination, counting all
matching asteroids per location and returning the best matching ore
percentage if requested. Future in-game text commands can narrow from
system to sector to individual asteroids without paging through rocks
from a single location. The `asteroid.summary` RPC aggregates all
visible records in one sector, one system, or the universe. It returns
counts and each recorded ore's minimum, maximum and average percentages.
The same worker handles these read requests and applies membership
permissions before aggregation. No caching is needed for the initial
implementation; request summaries when the displayed location changes,
not on every frame. The `asteroid.scan` RPC writes a new or updated scan
using the rules above. Actual game collection is future work.

## Processes

Start with exactly two server processes:

```text
VO Lua client / RmlUi desktop client
                 |
             TCP / JSON
                 |
           Main process
          (Linux::Event)
                 |
          Asynchronous IPC
                 |
          Database worker
                 |
              SQLite
```

The main process owns network connections, RPC dispatch, authenticated identities, chat, live sightings, and message delivery. Keep temporary state in memory.

The database worker owns all SQLite access for the running server, both reads and writes. Use WAL mode. The main process must not open the database or run SQL. Even a read can take long enough to delay network events. The local operator-only `tools/skynet-admin` command is a maintenance exception: it directly opens an existing, version-checked database and makes a short, serialized privilege change. It never runs in the event loop or through a network request.

Launch the worker as a separate executable, `bin/skynet-db-worker`, using
Linux::Event::Kernel::Process. Private anonymous pipes carry JSON through
STDIN and STDOUT. Keep diagnostics on STDERR. The worker uses a blocking
request loop, not an event loop, because SQLite work is synchronous and
requests run one at a time. Closing STDIN is the normal way to stop the worker;
the main process waits for it to exit.

Initialize a new SQLite database in the worker, and wait for the worker's
first successful ping before accepting clients. The development database
defaults to `skynet.sqlite3`; change its location with `--database PATH`.
Use SQLite's application ID and schema version to identify a Skynet
database. Refuse unrelated files instead of modifying them. The first
schema contained only a development counter. Version 2 adds players and
characters via an in-place migration that preserves the counter. Version 3 adds alliances, a nullable alliance ID on each character,
and persistent invitations while preserving existing data. Version 4 adds
named permission grants, retaining all previous data and administrator
authority without granting new powers to regular members. Version 6
unifies public and alliance-owned asteroid records, migrating any version
5 historical data into ordinary public records. Version 7 seeds the new
default asteroid reading grant for current members once. Version 8 seeds
the new asteroid writing grant once, without restoring revoked read grants.
Version 9 seeds the three new intelligence grants for current members once,
without restoring revoked asteroid grants. Version 10 adds a per-alliance
standing revision and standing records, and grants standing reading once.
Version 11 adds warranty expiration timestamps without changing the base
standing, revision or previous permission grants. Warranty editing is not
a default member grant. Version 12 adds a separate `player_web_credentials`
table linked to the existing player ID. The `players` username and password
hash remain game-only. Migration does not grant website access to any
existing account. Version 13 adds `player_web_email` with separate verified
and pending addresses, a verification token hash and its expiry. No existing
credentials or permissions change. Version 14 adds separate password reset
token hashes and expiration times to that table. Recovery changes only the
website password and revokes that player's website sessions. Version 15
adds `player_settings` and `character_settings`. Both tables store
named preferences only when saved. The server supplies defaults for
missing values. The worker checks ownership and the setting allowlist.
Website writes notify the affected game connections after settlement;
the game reads its own snapshot. These preferences do not change
permissions or store local connection details.
Version 16 adds `player_web_credentials.is_admin`, defaulting to 0 for
all accounts. The global role is never given to a game connection; the
worker reads the current flag for each privileged website operation.
Version 17 adds nullable `characters.vo_character_id` with a unique
index and a positive integer check. Existing records remain unlinked.
Only a website administrator may explicitly link a legacy record.
Skynet's internal character IDs and foreign keys are unchanged. The
name-based login and its existing name constraint remain for this
migration stage until the upgraded game plugin and login API are ready.
Password hashing and
verification run in the database worker, using Argon2id with a random salt.
Restrict the production database and its sidecar files to the server user.

Use Linux::Event for process lifecycle and asynchronous communication. Do not add an external message broker, an ORM, or a pool of workers at the start. Measure performance before adding more processes.

## Code layout

This is the intended layout as features are added. Do not create empty modules just to fill it out.

```text
bin/
    skynet-server
    skynet-db-worker
lib/
    Skynet/
        Server.pm
        Connection.pm
        Player.pm
        Character.pm
        Protocol.pm
        Sector.pm
        RPC.pm
        RPC/
            Handler.pm
            System.pm
            Account.pm
            Alliance.pm
            Chat.pm
            Asteroid.pm
            Presence.pm
            Sighting.pm
            Admin.pm
        Database.pm
        Database/
            Worker.pm
            Account.pm
            Alliance.pm
            Asteroid.pm
t/
tools/
    desktop-client/
docs/
    architecture.md
    api.md
Makefile.PL
README.md
LICENSE
```

| Module | Responsibility |
| --- | --- |
| Skynet::Server | Event loop, listener, active connection registry, and message delivery. |
| Skynet::Connection | A thin subclass of Linux::Event::IO::Sock::Stream. Handles transport, connection settings, state, and lifecycle. |
| Skynet::Player | Authenticated Skynet account identity and account-level permissions. |
| Skynet::Character | Character identity and confirmed alliance membership. Live location belongs to its connection. |
| Skynet::Protocol | Shared JSON encoding, decoding, and basic message validation. No socket, player, or database logic. |
| Skynet::Sector | Convert numeric game sector IDs to map locations and back, using the original universe mapping. |
| Skynet::RPC | Routes requests to the proper RPC category and method. |
| Skynet::RPC::* | Application operations grouped by subject. |
| Skynet::RPC::Handler | Shared identity-scoped request callbacks and alliance authorization; no remotely callable RPC methods. |
| Skynet::Database | Main-process database request API, pending callbacks, IPC, and worker lifecycle. No SQL. |
| Skynet::Database::Worker | SQLite connection, schema setup, and operation dispatch, in the database process. |
| Skynet::Database::Account | Account and character SQL and password verification, in the database process. |
| Skynet::Database::Alliance | Alliance membership, invitations and authorization checks in the database process. |
| Skynet::Database::Asteroid | Offline historical data import, permission-aware searches, summaries and scan submission in the database process. |

Begin each named function with a short comment that explains its purpose. Keep comments clear and update them when the function changes.

Prefer composition and clear responsibilities. Use Stream subclassing where it helps reuse Linux::Event framing and tuning; do not wrap a Stream in another connection object. Keep executable scripts thin.

## Website account ownership

The planned account website at intergalactic-trade.org will use HTTPS.
Each player has one permanent player ID and two separate logins:

- The website login controls the account and its game credentials.
- The game login is used by the VO plugin (and the current desktop client).
  It cannot manage website ownership.

The usernames may match or differ, but the passwords must differ. Store
independently salted Argon2id hashes in separate tables. Only the private
database code may create website credentials or verify website passwords.
The game RPC and its worker operation list do not expose those methods.
New managed accounts create both logins in one transaction. Existing
development accounts can gain website credentials only through a trusted
provisioning process; knowing a game password must never prove that someone
owns the website account.

The private server method `change_game_credentials` now changes the game
username and password together. It takes the player ID from the trusted
website session, checks the current website password in the database worker
and rejects a new game password equal to the website password. It never
changes the website credentials, player ID or character ownership. The
private worker operation is not a game RPC.

While a change is pending, the server pauses new privileged game requests
and broadcasts for that player. On a confirmed change, it closes all game
and desktop connections for that player before reporting success. A failed
change leaves sessions active. An unknown write outcome closes the affected
sessions as a precaution. If a request times out, the server waits for the
actual database result before releasing the pending state. Work already
submitted before the change may still finish; it cannot be undone. The
worker handles requests and replies in order, so an earlier login cannot
escape revocation.

The private website account backend (`Skynet::Web::Accounts`) now runs in
the main process. It uses the same asynchronous database worker for signup,
website login and account details. It owns random, short-lived website
sessions in memory. New credentials must have passwords of 10 to 256
characters; the development game RPC is unchanged. Account details and
credential changes derive their player ID from the verified website session.
A successful credential change also replaces the requesting website session
token. See [the website account backend](web-accounts.md) for the internal
API and remaining deployment requirements.

The optional HTTP account adapter uses Linux::Event::HTTP on the same loop
and listens only on 127.0.0.1. It is disabled by default. The HTTPS reverse
proxy must preserve the expected Host and overwrite X-Forwarded-Proto and
X-Real-IP. The adapter requires exact same-origin JSON writes with a custom
header, uses host-only Secure HttpOnly SameSite cookies, and limits body
sizes and account requests. See [the account HTTP API](web-http.md).

The website has a static HTML page, a stylesheet and a JavaScript client
served by the optional HTTP listener. It uses the account API, keeps the
session in an HttpOnly cookie, and adds no runtime dependencies.
Next, configure the HTTPS proxy on the Skynet VPS. Point `skynet.intergalactic-trade.org` to the VPS and link to it from
the ITO website. Keep the site and game interfaces separate. Before public
access, validate the reverse proxy's
security, request timeouts and abuse controls. Website passwords must never
travel over the game connection. The game connection currently uses
plain TCP; interception can still expose game credentials and messages.
This design limits the damage to account ownership, but does not encrypt
the game connection. Public game listeners accept only website-linked
accounts. Game registration and test diagnostics remain local-only.

## Connections, players, and characters

A Skynet player account is independent of a Vendetta Online character. A player can own multiple characters. Each character has its own alliance membership and alliance permissions. A player can use the desktop client without having an active game character.

The server tracks active connections. A connection references a player after successful login and a character after selection. Neither the player nor the character owns a connection. A selected character must belong to the authenticated player. When the VO
plugin logs in, it obtains the currently active character from the game,
then includes the game-provided name in the login request. The server
authenticates the account first, then attaches or finds the character and
selects it for that connection. Repeated game logins reuse the character
record. Do not impose Skynet-specific character name rules. The desktop
client logs in without a game character and uses the existing character
list rather than manually creating characters. The game connection uses
its login character for the session. The desktop client can switch characters without logging out. An in-game client uses one character for its game session. Multiboxing may produce several active connections for the same player account, each using a different character. Track these connections separately; logging in as one character must not disconnect the player's other characters. A desktop client may select the same character that is active in an in-game client. Both connections remain active and can use that character's alliance permissions.

Store connection-specific state using Linux::Event's `data` accessor. Create a fresh state hash for every accepted Stream; do not share a mutable hash across clients.

```perl
$stream->data({ player => undef, character => undef });
# After a successful login:
$stream->data->{player} = $player;
# After a successful character selection:
$stream->data->{character} = $character;
```

Provide short accessors such as `$client->player`, `$client->character`, and `$client->authenticated` on the Connection subclass.

A new connection has no player or character. Successful registration also logs the player in. Login loads a trusted player identity and account permissions. Character selection loads the character's membership. Additional live permissions can be loaded as needed. When a connection closes, remove it from the registry and release both references. Do not change persistent identities. Ignore login and character selection results that arrive for a closed connection or an outdated request.

The server must use the authenticated player and selected character instead of trusting names, alliance IDs, or permissions claimed in incoming messages. Account-level actions use player permissions. Alliance actions use only the selected character's membership and permissions; do not combine permissions from multiple characters on the same account. Update active authorization state when permissions or the selected character change. Avoid circular references; use weak references when an owned object needs a reference back to its owner.

## Protocol and RPC

Both clients use the same network protocol: persistent TCP with JSON messages. Use Linux::Event's native framing instead of writing another framer. The wire format is U32BE: a four-byte unsigned big-endian payload byte count followed by UTF-8 JSON, with a 65,536-byte payload limit. The server and desktop client use the native framer; the VO client uses raw TCP and a matching Lua framer. Confirm framing behavior in tests. The private database-worker pipe protocol is unchanged. The VO plugin does not currently support TLS. Use the separate HTTPS account website for account ownership and credential management. Plain TCP does not protect game credentials or private messages from interception; Public listeners accept only game credentials for accounts linked to a website account. The worker checks that link before authenticating. Game registration and test diagnostics are limited to explicitly loopback listeners. For local tests, any nonempty password is accepted. The website requires new passwords of 10 to 256 characters. Public game login requires the permanent VO character ID and current name. Schema 18 preserves Skynet record IDs and removes the old uniqueness rule on account and name. A linked ID cannot move to another account. A matching unlinked legacy record requires administrator approval rather than a guessed link. The client supplies the ID; Skynet cannot independently prove VO ownership. Name-only and account-only login remain loopback development features.

Schema 20 replaces retirement and restoration with permanent character
removal through the website administrator. It rebuilds the characters
table with SQLite AUTOINCREMENT while preserving all existing IDs and
relationships. Previously retired records remain visible to administrators
until explicitly removed. The worker deletes the character and its
settings, membership, grants, and incoming and outgoing invitations in
one transaction. Current alliance administrators must transfer leadership
before removal. The main process pauses character-scoped work and delivery
during the authorized change and closes affected sessions on successful or
uncertain settlement. Other characters remain active. A later login from
the same VO ID creates a new Skynet ID with default character settings.
Standings and warranties are keyed by permanent VO ID, so they survive
character removal. Shared asteroid data is also unchanged.

Actions use a category and method name, such as:

```json
{"action":"asteroid.search","ore":"Xithricite","minimum":80}
```

Register trusted RPC category objects once during startup. Validate the action name and resolve its category through this registry. Use Perl's `can()` to look up the method with an `rpc_` prefix within that category. Invoke the returned code reference. Unknown or malformed actions must not invoke code.

For example, `asteroid.search` invokes `rpc_search` in `Skynet::RPC::Asteroid`. Adding another handler to an existing category requires only the new method. Reserve the prefix for remote handlers; never load a package from a client-supplied name or dispatch directly to an unrestricted method name. Do not expose internal helpers through inherited or imported RPC-prefixed names.

The RPC layer checks permissions and validates operation arguments. Finding a method does not grant permission to use it.

The [client API reference](api.md) records the implemented wire protocol.
Update it in the same change as any new or changed RPC, event, field or
permission. Keep planned features here in the architecture rather than
presenting them as available calls. The API documentation test checks
that all existing RPCs are documented and their example JSON is valid.

## Message delivery

The server owns recipient selection. RPC methods do not iterate through
connections themselves. With no filters, `broadcast` sends only to
authenticated connections. All supplied filters must match. It accepts
`require_character`, `player_id`, `character_id`, `alliance`, and a
trusted `character_ids` array. An empty array sends to nobody. An
alliance filter matches only confirmed memberships that are not changing.
Reject undefined IDs and unknown filters instead of sending to the wrong
audience.

Public chat requires a selected character. Alliance chat requires confirmed
membership; all members may send and receive it for now. The main process
delivers chat without consulting the worker for each message. It does not
store chat history.

For alliance intelligence, the shared RPC helper checks permissions in the
worker using the trusted character and alliance, then checks that the
connection's identity and confirmed membership still match. The worker
can return an array of characters with a particular receiving grant.
Use that authorized list with the existing broadcast API:

```perl
$server->broadcast(
    $message,
    alliance      => $authorized->{alliance_id},
    character_ids => $authorized->{character_ids},
);
```

This keeps permission checks in one place. Presence snapshots require
`presence_read`. Sightings require `sighting_report` to send and
`sighting_receive` to receive. The worker resolves both sighting grants on
each report. The main process also rechecks recipient alliance membership
at delivery time.

Presence locations are stored on the owning game connection. Desktop
connections do not count as game presence. The server builds alliance
presence snapshots from active game connections, deduplicating by
character and preferring the most recent report. Closing the connection
or logging out removes its location.

Game clients may subscribe to presence with one worker permission check.
`Skynet::Presence` keeps a single in-memory roster per watched alliance
and sends only changed rows or removals, in revision order. Login,
location updates, logout, disconnect and membership changes refresh the
roster. No timer or additional database request is needed for each move.
Game and website edits to `presence_read` pause the target's subscription
before the write. Membership and credential changes also pause delivery.
A data-free invalidation clears the client cache and requests fresh
authorization after settlement. Old pending authorizations cannot
restore invalidated subscriptions.

Sightings use the reporting session's last recorded sector and only
contain the observed character's name, reporting character, location and
server timestamp. They are live events, not persisted history.

RPC category objects may use a weak reference to their owning server. Keep the messaging code in the server rather than adding a separate message bus.

## Asynchronous database access

The database interface accepts a named operation, parameters, and a callback:

```perl
$database->request(
    'asteroid.search',
    { ore => 'Xithricite', minimum => 80 },
    sub ($result) {
        # Use the result.
    },
);
```

The main process assigns a request ID and stores the callback in a pending-request hash. Only the ID, operation, and parameters travel to the worker. The worker executes the named operation, then returns the ID and a result or error. The main process removes the pending entry and invokes the callback.

Use Perl code references and closures. Do not send callbacks or live Perl objects across the process boundary. Keep SQL in the database worker; do not accept SQL from network clients.

Handle errors, timeouts, worker exit, and pending-request cleanup in the database interface. A late response must not send private data to a disconnected or no-longer-authorized client, including one that has switched characters. A membership mutation may still commit after its requesting connection logs out or its request times out. For those writes, `Skynet::Database::request` accepts an optional settlement callback that runs before the ordinary callback on the actual worker response, or reports an unknown outcome if the worker fails. It stays within the pending-request limit even after the ordinary callback expires. Apply confirmed membership changes to all sessions of the affected character; suspend private delivery while the change is pending, and invalidate membership if the outcome is unknown. Keep the request and response logic together in RPC handlers where it aids readability. Do not split out separate callback or request-tracking modules initially.

## Desktop client

Develop a desktop client alongside the server in `tools/desktop-client/`. Use Perl, Linux::Event, and the existing RmlUi bindings with SDL3/OpenGL. Keep client GUI dependencies separate from server dependencies, so the VPS does not need graphics libraries.

The desktop client uses Skynet::Protocol and the same network protocol as the in-game Lua client. It was used to test server features. It is no longer required for normal Skynet use. Account, alliance and global administration belong on the HTTPS website, not the game protocol.

Keep desktop client code, RmlUi assets, and its tests in its own tools directory.

Players should eventually be able to manage their linked characters, for
example removing a character deleted in-game or changing its alliance.
The server owns these operations and enforces alliance permissions. The
management UI may be a web interface later instead of or in addition to
the desktop client. Do not decide that UI or implement a web server yet.

## Development and testing

Build in small steps. Review and test each step before adding the next. Do not implement features simply to complete the planned directory layout.

1. Start a minimal foreground TCP server, accept and close connections, and shut down cleanly.
2. Add the Connection subclass, native framing, Protocol, and a small RPC round trip. Add the initial desktop client as soon as there is something to exercise.
3. Test multiple connections, bad messages, and unknown actions.
4. Start and stop a database worker and demonstrate asynchronous request/response callbacks.
5. Add SQLite in the worker, test reads and writes, and verify the network loop remains responsive.
6. Add account login, player and character association, and permission checks.
7. Add alliance membership and administration, chat, sightings, and asteroid operations in small, tested steps.
8. Import and validate a copy of the Flyboy data before deploying it.
9. Add production deployment and remote administration when needed.

Run the server in a terminal during development. Use STDOUT for useful diagnostics and STDERR for errors. Never log credentials. Ctrl+C must shut down the server and worker cleanly. No daemonization or systemd unit is needed during development.

Use temporary databases and isolated network ports for automated tests. Test disconnects, permission changes, unknown RPCs, stale responses, and worker failures as their features are added. Every new server feature should have automated tests and, where appropriate, a way to exercise it in the desktop client.

## Decisions still open

- How to retrieve a stable in-game character identifier and verify ownership.
- The eventual user interface for managing linked characters and their alliances.
- Production transport security and authentication method, based on VO networking and frame-time testing.
- Final database schema, indexes, migration details, and data attribution.
- Detailed wire response and error formats, permission catalog, and defaults beyond the agreed baseline.

Do not let these open questions delay the minimal network foundation. Resolve each before implementing the feature it affects.

## Character standings

Store character standings in SQLite by alliance and permanent VO character
ID, even if the pilot has not joined Skynet. Names are display labels.
There is no foreign key to the Skynet character table: deleting and
re-creating a Skynet character does not clear its standing or warranty.
Different VO IDs with the same name never share a record. Schema 21
intentionally discards the old pre-release name-only records instead of
guessing their identities. Ally, neutral and KOS are explicit
values; a missing record means unknown. Include an optional note. A regular
member can read by default; only administrators and delegated editors can
write. The worker checks both the selected character and current grant.

The worker returns a small bounded page ordered by VO ID and an alliance revision.
Every committed edit increments that revision and selects the authorized
readers in the same transaction. The main server sends the resulting event
to those readers in the confirmed alliance, even if the editing session
disconnects before the worker reply. When a member's standing or warranty grants or
membership change, sessions that have used the standings API are notified
to discard the cache. The client also clears standings when selecting a
different identity or disconnecting. A revision gap or an invalidated
snapshot causes a new list load. Thus the game can look up a target locally
without a network request. No global or inter-alliance standing is implied.

## Warranty protection

An alliance may grant a character time during which the alliance agrees not
to attack that character in the game. Skynet records protection, not the
in-game payment. The character need not have a Skynet account.

A standing record can have a base standing, a warranty expiry, or both.
They are independent: permanent standing edits do not alter the warranty,
and warranty edits do not alter the base standing or its note. A warranty
overrides the base standing while the server's current Unix time is earlier
than its stored expiration. At expiration the base standing becomes effective
again, or unknown if none exists. Keep the expired timestamp for display and
renewal; expire by comparing timestamps, not by writing SQLite or allocating
a timer for every character.

Only administrators and members with `warranty_write` can grant, extend
or revoke a warranty. `standing_read` controls viewing the combined cache
and receiving updates. The worker starts a new or expired warranty at the
current server time; extend an active warranty from its existing expiry.
A grant accepts positive whole seconds, up to 315,360,000 seconds per grant.
Each successful edit increments the existing standing revision and uses
the same permission-filtered change event. No separate cache or event
stream is needed. The server sends its current Unix time with snapshots and
changes; the client can use monotonic elapsed time to estimate remaining
protection without further network traffic. Payment processing and automatic
enforcement are outside the server's current scope.
