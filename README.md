# Skynet Server

Skynet is a new Perl server for Vendetta Online, built on Linux::Event.
It will bring together Skynet's alliance features and Flyboy's asteroid data.

See [the architecture](docs/architecture.md) for our agreed design and
development plan. The [client API reference](docs/api.md) documents every
implemented RPC and event for the desktop and game clients.

## Requirements

- Linux
- Perl 5.36 or later
- Linux::Event 0.122 or later
- Linux::Event::HTTP 0.005 or later (for the optional account HTTP listener)
- JSON::PP (included with Perl)
- DBI and DBD::SQLite 1.76 or later (used only by the worker)
- Crypt::Argon2 0.010 or later (used only by the worker)

Install the server dependencies with `cpanm Linux::Event Linux::Event::HTTP DBI DBD::SQLite Crypt::Argon2`
if they are not already installed.

## Current milestone

The server currently accepts TCP connections, tracks them, and closes them
when they disconnect or the server stops. Native U32BE framing carries UTF-8 JSON messages, using a four-byte
big-endian payload length. The categorized RPC router supports `system.ping`. The
standalone database worker accepts asynchronous requests over private pipes.
It owns all SQLite reads and writes. A development counter tests persistent
storage. Development accounts support registration, login, logout and
automatic game character association, listing and desktop selection. Alliance
creation, invitations, basic membership, delegation of invitation permission,
live public and alliance chat, Flyboy import, and permission-aware asteroid
searches, ore summaries and scan submission are now available. Alliance
intelligence includes online game presence, sector reports, live sightings, persistent character standings and timed warranties.

Run it from the repository root:

```sh
perl bin/skynet-server
```

The default address is `127.0.0.1:6736`, so only local clients can connect.
The worker creates `skynet.sqlite3` in the current directory. It uses WAL mode
and the server waits for the worker to initialize before it starts listening.
To select a different local port or database file, run:

```sh
perl bin/skynet-server --port 6767 --database skynet.sqlite3
```

In another terminal, test the connection:

```sh
perl tools/skynet-ping --port 6767
```

Omit `--port` when using the default port 6736. This tool sends a framed
`system.ping` request and checks for `system.pong`. Plain JSON lines sent
through `nc` no longer work. Update the server and clients together.
Unknown actions and malformed JSON are ignored. Incoming payload lengths
over 65,536 bytes close the connection. Press Ctrl+C in the server
terminal to stop it.

Use the desktop client's Database Ping to test IPC; the response is
`system.database_pong` with `ok: 1`. The worker starts and stops with the server.

The following test actions allow you to check storage from either client:

- `{"action":"system.counter_read"}` reads the current value.
- `{"action":"system.counter_increment"}` adds one and returns the new value.

The replies use `system.counter_read_result` and
`system.counter_increment_result`, with `ok: 1` and a numeric `value`.
Restart the server with the same database and read the counter again; it
should retain its value. These are temporary development operations.

Do not point the server at an old Flyboy database. The worker refuses to
initialize a database that is not empty or marked as a supported Skynet
database. Version 1 through 22 Skynet databases are migrated to version 23
automatically, preserving the counter, accounts, characters, alliances,
invitations, permission grants, and any imported asteroid data. Version 6
uses the same asteroid tables for public and alliance-owned records.
Versions 7 and 8 grant existing alliance members the new default asteroid
reading and writing permissions, respectively, once. Version 9 adds the
new default presence and sighting grants. Version 10 adds alliance standing records
and the default standing reading grant. Version 11 adds independent warranty
expiration times to those records, preserving existing standings and grants.
Version 12 adds separate website login credentials. Existing game accounts
keep their IDs and passwords; they receive no website login automatically.
Version 13 adds pending and verified email addresses. Existing accounts can
add email from the account page; they are not locked out.
Version 14 adds one-use website password reset tokens for verified email
addresses. It does not change existing logins.
Version 15 adds account and character plugin preferences. Existing players
use the defaults until preferences are saved.
Version 16 adds a website-only Skynet administrator privilege. Nobody
receives it automatically. Version 17 adds optional, unique VO character
IDs. Existing character IDs, memberships and preferences stay unchanged;
no VO IDs are guessed from names. Version 18 allows different VO characters
to share a name and uses the permanent VO ID for game login. It preserves
all Skynet IDs and existing relationships. Version 19 added character retirement. Version 20 replaces retirement and restoration with permanent character removal and prevents Skynet character IDs from being reused.
Version 21 keys standings and warranties by permanent VO character ID.
It intentionally clears the old test name-only standings and warranties.
All other data and permission grants are retained.
Version 22 adds optional player faction IDs and guild tags to character
records. Old characters keep all their existing data. The updated game
client sends its current faction and guild at login; the website uses
the actual VO faction colors and displays the guild tag before the
name. Unknown data is left blank, and older clients do not erase known
appearance data.
Version 23 adds persistent asteroid contribution offers between alliances.
Existing asteroid and alliance records are unchanged by the upgrade.
Presence and sightings themselves
are temporary and are not stored in SQLite.
The worker restricts database files to the owner.
Keep custom database paths and their WAL files out of Git.

## Skynet administrators

Skynet administrators are separate from alliance administrators. Use the
local operator tool to grant or revoke the service-wide role. First start
the updated server so that it migrates the database. Use the actual path
from the server's `--database` option and the **website** username.

```sh
perl tools/skynet-admin --database skynet.sqlite3 list
perl tools/skynet-admin --database skynet.sqlite3 grant MyWebUsername
perl tools/skynet-admin --database skynet.sqlite3 status MyWebUsername
perl tools/skynet-admin --database skynet.sqlite3 revoke MyWebUsername
```

Run the tool as the database owner. It will not create a database or
change credentials. Grants and revocations take effect on the next web
request, even in existing sessions. Sign in to the account website and
open **Administration** to see all registered accounts and their Skynet
roles. Refresh account details if you have just been granted access.
The Characters list lets a Skynet administrator link a legacy record to
its original permanent VO character ID. Link only when you know the ID
belongs to that same character. A link cannot be overwritten or shared
with another record. Update the game plugin when upgrading to version 18.
New characters are linked on first login; a legacy character with an
unlinked matching name on the same account must be linked by an administrator
before login. Ask the player to run `/skynet account character` in VO to
get the ID, and confirm it belongs to the original character before linking.
A different VO ID never inherits a linked character's alliance or settings.
The plugin supplies its own ID; Skynet cannot prove ownership with VO.

### Remove a character

In the website's **Administration** page, select **Remove** and confirm
the Skynet and VO IDs. Removal is permanent. It ends any game sessions
for that character, removes its database record, character settings,
alliance membership, permission grants and pending invitations (both
sent and received). Other characters and account-wide settings remain
unchanged. An alliance administrator must transfer leadership or disband the
sole-member alliance before removal.

When the same VO character logs in again, Skynet creates a new record
with a fresh Skynet ID, default character settings and no alliance.
Skynet never recycles removed character IDs. Previously retired records
are retained during upgrades and can be removed explicitly from the
Administration page; they are not silently deleted. Standings and warranties are keyed by permanent VO ID and are not
changed by Skynet character removal. Shared asteroid data is also unchanged.

To exercise the worker by itself:

```sh
printf '%s\n' '{"id":1,"operation":"system.ping","params":{}}' | perl bin/skynet-db-worker --database skynet.sqlite3
```

For a graphical test tool, see the [desktop client](tools/desktop-client/README.md).

## Accounts and alliances

A loopback listener (127.0.0.1 or ::1) allows local test accounts and
development diagnostics. On a public listener, players must create
their accounts through the separate HTTPS account website. Only
website-linked game accounts can log in on a public listener.
Authenticated game RPCs have the same permission checks in both modes.

The game transport is plain TCP, not TLS. Use separate game credentials
and do not reuse a website or VO password. Character ownership is not
verified.

The database now supports separate website and game credentials for the
same player. Website passwords must differ from game passwords. Website
login and account setup are private database operations, not game RPCs.
The private server credential-change method checks the current website
password and closes all game and desktop sessions for the player after a
successful change. Website ownership and character IDs are unchanged.
The private [website account backend](docs/web-accounts.md) now supports
signup, website login, expiring sessions, account details, logout, and game
credential changes. The optional [account HTTP API](docs/web-http.md)
listens only on loopback behind a trusted HTTPS proxy. It is off by default.
The [player account website](docs/web-http.md#account-website) provides
signup, login, account details, game credential changes and logout. After
signing in, players can also view their linked characters and each
character’s current alliance and role. Players can create an alliance
for any of their unallied characters without logging into the game.
They can also send invitations (when permitted), and accept or decline
invitations to their own characters. Invitations can be sent to
characters in other alliances and declined without leaving. Members can view the alliance roster
and leave; administrators can remove other members and manage their
individual permissions. Administrators can transfer authority to another
member through the website, then leave as a regular member.
Administrators may contribute their private asteroid scans to the public
collection or offer them to another alliance. The receiving administrator
must accept before any private data is copied. Existing scans are never
overwritten. A sole administrator may disband the alliance after resolving
pending offers, choosing to publish or discard the remaining private scans.
The **Settings** view allows players to change account-wide and
per-character plugin preferences. Each change is saved immediately and
connected game plugins refresh their settings. The game displays that use
the preferences are still in development.
The server supports managed-account login on a public TCP listener.
Game login does not use the HTTPS proxy. Remote login attempts are limited
per username and across the server.
The [mail module](docs/mail.md) sends styled verification messages through
msmtp without blocking the server. New website accounts supply an email
address. Existing accounts can add or change theirs after signing in.
Players with verified email can recover their website password using
**Forgot password?** on the login page. Recovery does not change the game
password or disconnect game sessions.

The desktop client supports account registration, login, character
selection, alliance management, public and alliance chat, and alliance
intelligence. For the
wire format, permissions and examples, see the [client API reference](docs/api.md).

To simulate a game login before the VO plugin is built, register a
disposable local account in the desktop client, then open a separate
simulator:

```sh
perl tools/desktop-client/skynet-client --simulate-game
```

Connect, enter the account credentials and a name in **Current game
character**, then click **Game Login**. The simulator sends the same
account login RPC as the future VO plugin. The simulator keeps its
connection open so it remains logged in while you test the desktop.

Click **Refresh** in the logged-in desktop client, choose the character in
the list, and click **Select**. See the
[desktop client guide](tools/desktop-client/README.md) for more testing steps.

## Alliance intelligence

The **Intelligence** tab shows the selected character's alliance members
who are connected through game sessions and their last reported sectors.
The tab refreshes presence while open and receives live sightings.
Administrators can manage presence reading, sighting reporting and
sighting receiving separately. See the [intelligence API](docs/api.md#presence-and-sightings)
and [desktop testing guide](tools/desktop-client/README.md#test-intelligence).
In the **Standings** subtab, permitted members can read, search, assign and remove
character standings keyed by permanent VO ID. Each alliance has its own list; the target need not have
a Skynet account. Authorized warranty editors can grant, extend or revoke
protection without changing the base standing. The cache calculates the
remaining time locally. See the [standing and warranty API](docs/api.md#character-standings).

## Asteroid data

All public asteroid records can be searched without logging in. The initial
data comes from Flyboy, with credit to ITO and the original contributors.
If you already imported Flyboy, the version 6 migration moves those records
into the ordinary public tables automatically; do not import again. Otherwise,
first convert the original SQL backup using the [conversion instructions](tools/flyboy-import/README.md).
Keep that staging file and the original backup outside Git.

Stop Skynet, back up your existing Skynet database, then run this from the
repository root (adjust the paths if necessary):

```sh
perl bin/skynet-db-worker --database skynet.sqlite3 --import-flyboy flyboy-staging.sqlite3
```

This upgrades an existing Skynet database if needed, then seeds the public
records in one transaction. The source is read-only. The importer refuses
to replace existing public records, and failed imports leave no partial
records. Start Skynet normally using the same database path.

Use the **Asteroids** tab in the desktop client to search individual
asteroids, group results by sector or system, and view ore summaries
for a sector, system or the entire universe. Public data is visible
to everyone. Alliance data is available only to authorized characters.

For search fields, summaries, pagination and access rules, see the
[asteroid API](docs/api.md#asteroids). The scan RPC accepts scans from
game sessions. The actual VO plugin is not implemented yet, and there
is deliberately no desktop scan submission form.
See [historical data review](docs/flyboy-data.md) for more about the
imported data.

## Tests

From the repository root, run:

```sh
perl Makefile.PL
make test
```

Or run the tests directly:

```sh
prove -lvr t
```

The tests use loopback connections and kernel-selected ports. No production
configuration, existing database, or GUI is needed. Each test creates its
own temporary database, and the tests check persistence and responsiveness
while SQLite is locked.
