# Skynet Server

Skynet is a new Perl server for Vendetta Online, built on Linux::Event.
It will bring together Skynet's alliance features and Flyboy's asteroid data.

See [the architecture](docs/architecture.md) for our agreed design and
development plan.

## Requirements

- Linux
- Perl 5.36 or later
- Linux::Event 0.122 or later
- JSON::PP (included with Perl)
- DBI and DBD::SQLite 1.76 or later (used only by the worker)
- Crypt::Argon2 0.010 or later (used only by the worker)

Install the server dependencies with `cpanm Linux::Event DBI DBD::SQLite Crypt::Argon2`
if they are not already installed.

## Current milestone

The server currently accepts TCP connections, tracks them, and closes them
when they disconnect or the server stops. Native newline framing carries UTF-8
JSON messages. The categorized RPC router supports `system.ping`. The
standalone database worker accepts asynchronous requests over private pipes.
It owns all SQLite reads and writes. A development counter tests persistent
storage. Development accounts support registration, login, logout and
automatic game character association, listing and desktop selection. Alliance
creation, invitations, basic membership, delegation of invitation permission,
live public and alliance chat, Flyboy import, and permission-aware asteroid
searches and ore summaries are now available.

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

In another terminal, connect with a TCP client such as `nc` (if installed):

```sh
nc 127.0.0.1 6767
```

Enter `{"action":"system.ping"}` and press Enter. The server should reply
with `{"action":"system.pong"}`. Unknown actions and malformed JSON are
ignored. Frames over 65,536 bytes close the connection. Press Ctrl+C in
the server terminal to stop it.

Send `{"action":"system.database_ping"}` to test IPC; the response is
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
database. Version 1 through 6 Skynet databases are migrated to version 7
automatically, preserving the counter, accounts, characters, alliances,
invitations, permission grants, and any imported asteroid data. Version 6
uses the same asteroid tables for public and alliance-owned records. Version 7 grants existing alliance members the new default asteroid reading permission once.
The worker restricts database files to the owner.
Keep custom database paths and their WAL files out of Git.

To exercise the worker by itself:

```sh
printf '%s\n' '{"id":1,"operation":"system.ping","params":{}}' | perl bin/skynet-db-worker --database skynet.sqlite3
```

For a graphical test tool, see the [desktop client](tools/desktop-client/README.md).

Do not expose this development listener to the public internet.

## Development accounts

**Local testing only.** Account actions are enabled only with a listener on
`127.0.0.1` or `::1`. The desktop client also refuses to send account actions
to other addresses. The transport is still plain TCP. Use a disposable test
password, not a VO password or a password used anywhere else. Character names
are unverified development records, not proof of in-game ownership.

Register an account with a case-insensitive username (3–32 letters, numbers
or underscores) and a nonempty test password. There is no minimum length or
composition rule for local development. The worker stores an
Argon2id password hash with a random salt, not the plaintext password. The
desktop inspector hides outgoing passwords.

| Action | Fields |
| --- | --- |
| `account.register` | `username`, `password` |
| `account.login` | `username`, `password`, optional `character_name` from the game |
| `account.logout` | None |
| `account.status` | None |
| `account.character_list` | None |
| `account.character_select` | `character_id` |

Each reply has the action name with `_result` appended and an `ok` field.
Registration logs in automatically, without selecting a character. Login returns a `player` identity and a
`character` identity (null for desktop login). Game login supplies its
current character name. After verifying the password, Skynet finds or adds
that character on the account and selects it for this game connection.
A repeated game login reuses the existing character ID. The desktop client
logs in without a character name, retrieves its list of characters and
allows selection. Selection returns a `character` identity; listing returns
`characters` and status reports the current player and character (or null).

Multiple connections can log in to the same account and independently
select their characters, including selecting the same character. Logout
affects only the requesting connection. Character actions use the
authenticated account; a client cannot select another account's character.

The game client is responsible for supplying the current character's name.
Skynet imposes no naming rules beyond a nonempty value. For now, the server
matches names within an account to existing Skynet character IDs. These are
not verified VO identities. We will investigate stable game IDs and verify
ownership before production use. The actual VO plugin, character removal,
additional alliance permissions, and production transport security are future work.
Character management may use a web interface later.

To simulate a game login before the VO plugin is built, register a disposable
local account in the desktop client, then open a separate simulator:

```sh
perl tools/desktop-client/skynet-client --simulate-game
```

Connect, enter the account credentials and a name in **Current game
character**, then click **Game Login**. The simulator sends the same
account login RPC as the future VO plugin. You can also use
`nc 127.0.0.1 6736` and enter a JSON line using your test account:

```json
{"action":"account.login","username":"TestPlayer","password":"test","character_name":"My Pilot"}
```

Click **Refresh** in the logged-in desktop client, choose the character in
the list, and click **Select**.

## Development alliances

Select a character before using any alliance RPC. Each character can be
in only one alliance at a time. An alliance name must be nonblank and
at most 64 characters; names are unique (case-insensitive).

| Action | Fields |
| --- | --- |
| `alliance.create` | `name` |
| `alliance.status` | None |
| `alliance.find_character` | `name` (exact character name) |
| `alliance.invite` | `target_character_id` |
| `alliance.invitations` | None |
| `alliance.accept` | `invitation_id` |
| `alliance.decline` | `invitation_id` |
| `alliance.remove` | `target_character_id` |
| `alliance.leave` | None |
| `alliance.permission_grant` | `target_character_id`, `permission` |
| `alliance.permission_revoke` | `target_character_id`, `permission` |

All replies use the action with `_result` appended and an `ok` field.
Creating an alliance makes the selected character its administrator.
The administrator may send invitations and remove other members. The
administrator can also grant or revoke the `invite` permission for another
member of that alliance. A member with this permission can send invitations
but cannot grant permissions or remove members. The recipient must accept
the invitation to join. Joining clears any other
invitations for that character. A regular member can leave an alliance.
Administrators cannot leave or remove themselves until administration
transfer or alliance disbanding is implemented.

The `status` reply contains the current `alliance` (or null) and its
`members`. The alliance and each member include a `permissions` array of
effective permission names. The administrator has all implemented permissions.
Creating, accepting, leaving, removing, granting, and revoking also return
this status. Character lookup returns matching names and Skynet IDs without
exposing account usernames. Invitation listing returns only invitations
for the selected character.

The worker reads current membership and grants for each operation rather
than caching permissions. Changes apply across game and desktop connections.
Supported permission names are `invite` (send invitations) and
`asteroid_read` (read alliance asteroid data). Regular members receive
`asteroid_read` by default, but the administrator may revoke it. Grants
belong to a single character in a single alliance. Leaving or being removed
deletes all grants for that membership. Rejoining grants only the defaults. Revocation prevents
new invitations; previously issued invitations remain valid. Granting an
existing permission or revoking an absent one is harmless. The desktop
client can refresh membership to display changes made by another connection.

All alliance RPCs are still restricted to local development.

## Live chat

Select a character before sending or receiving chat. The initial channels
are `public` for all connected characters and `alliance` for characters
in the sender's confirmed alliance. Both game and desktop sessions may
receive the same message when they select the same character.

Send a single nonblank line of up to 512 characters:

```json
{"action":"chat.send","channel":"public","text":"Hello!"}
```

The server broadcasts a `chat.message` event and acknowledges the request
with a `chat.send_result` containing `ok`. For example:

```json
{"action":"chat.message","channel":"alliance","alliance_id":5,"sender":{"id":10,"name":"Pilot"},"text":"Hello alliance!"}
```

Sender identity and the alliance ID come from the server, not from request
fields. The sender also receives the event. Alliance chat is available to
all members by default; separate chat permissions are future work.

Chat runs in the main event loop without reading or writing SQLite per
message. Membership is loaded at character selection and updated across
sessions when the worker confirms membership changes. Alliance delivery
pauses for characters whose membership is changing. No messages are saved
on the server, and offline characters do not receive missed messages.
Chat is still limited to loopback development listeners.

## Asteroid searches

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
to replace existing public records, and failed imports leave no partial records. Start Skynet normally
using the same database path.

Use the **Asteroids** tab in the desktop client, or send a search RPC:

```json
{"action":"asteroid.search","system":"Odia","ore":"Ferric","minimum":80}
```

The optional fields are `system` (a name such as `Odia` or numeric system ID), `sector`
(a game location such as `Odia M-14` or its numeric ID, such as `5597`),
`ore` (exact ore name), `minimum` (0-100, defaults to 0 when an ore is
chosen), `group_by` (described below), `scope` (described below), and `offset` (defaults to 0). For an
individual asteroid search, supply a system, a sector, an ore,
or combine one location filter with an ore. Do not supply both system
and sector. A minimum requires an ore type. The desktop location field
accepts a system name or an individual sector.

The reply is `asteroid.search_result` with `ok`, `scope`, an
`asteroids` array, the `offset` and `next_offset` (null on the last page).
Each asteroid contains the numeric `sector`, `object_id`, and an `ores` object with only
its recorded percentages. An empty object means no ore data was recorded.
Searches by ore list the richest matching asteroids first. Sector-only
searches list them in object ID order. Each page contains at most 50 asteroids;
use `next_offset` with the same filters to fetch the next page. The desktop
client handles paging and displays sector names and grid coordinates for you.
Unmapped sector IDs remain numeric rather than being given invented names.

### Narrowing a search

Choose `group_by: "system"` or `group_by: "sector"` to receive one result
per matching location instead of many results from the same place.
Omitting it, or using `"asteroid"`, returns individual asteroid records
as before.

For example, a future game text command can first request matching systems:

```json
{"action":"asteroid.search","ore":"Ferric","minimum":80,"group_by":"system"}
```

Then list matching sectors inside a chosen system:

```json
{"action":"asteroid.search","ore":"Ferric","minimum":80,"system":"Odia","group_by":"sector"}
```

Finally request individual asteroids in the selected sector:

```json
{"action":"asteroid.search","ore":"Ferric","minimum":80,"sector":"Odia M-14"}
```

Grouped replies use the same action, scope and pagination fields, with
`group_by` and a `groups` array instead of `asteroids`. Each group has a
`name`, a numeric `system_id` or `sector`, and a `count` of all matching
asteroids in that location. With an ore filter, it also has
`best_percentage`, the highest matching percentage. For example, one group in
the system summary is:

```json
{"system_id":22,"name":"Odia","count":422,"best_percentage":100}
```

Grouping happens before pagination, so counts include every matching
asteroid, not just the first 50. A page contains up to 50 distinct
locations. Ore searches rank locations by highest percentage, then match
count. Without an ore filter, groups rank by match count; ties use the
numeric location ID. Grouped searches may omit all filters to browse
known locations in the requested scope. Pass the returned numeric ID in the next search's
`system` or `sector` field, or use its name for mapped locations.

The desktop client's **Show** selector lets you test all three modes.

The search treats all public records the same, regardless of their origin.
The future scan RPC will update existing public records for everyone and
keep new alliance discoveries private by default. Scan submission is not
available yet. See [historical data review](docs/flyboy-data.md).

### Data visibility

Searches and ore summaries use the same rules:

- Omit `scope`, or set it to `"public"`, for public data only.
- Set `scope: "visible"` to include public records plus records belonging
  to the selected character's alliance, if that character has the
  `asteroid_read` permission. The server checks this on every request.
- A guest, unaffiliated character, or member without this permission gets
  only public records. Other characters on the same account do not share
  membership or grants.
- If both public and alliance records exist for the same sector and object
  ID, only the public record is used.

The response reports the actual scope. It includes `alliance_id` only
when authorized to include alliance records. A client cannot choose an
alliance ID to query. The current local-development account restrictions
also apply to private asteroid data.

### Ore summaries

Use `asteroid.summary` to get all recorded ores for a single sector,
an entire system, or the universe:

```json
{"action":"asteroid.summary","sector":"Odia M-14","scope":"visible"}
```

```json
{"action":"asteroid.summary","system":"Odia","scope":"visible"}
```

```json
{"action":"asteroid.summary","scope":"visible"}
```

The reply is `asteroid.summary_result`, with `ok`, `scope`, and
`location` (its type, name, and numeric ID when applicable). It includes
`asteroid_count`, `sector_count`, `system_count`, `asteroids_with_ore`,
and `asteroids_without_ore`. The `ores` object contains one entry per
recorded ore, for example:

```json
{"Ferric":{"count":3,"min_percentage":20,"max_percentage":90,"average_percentage":63.33}}
```

Each entry counts the asteroids with a recorded percentage for that ore
and gives its minimum, maximum, and average percentage. Averages use only
recorded values and are rounded to two decimal places. Missing data is
not treated as zero. An empty location returns zero counts and an empty
ore object. These are statistics about known records, not estimates of
unscanned rocks or total ore mass.

There is no pagination or ore filter for summaries. Leave the location
empty in the desktop client and click **Ore summary (all ores)** for
universe totals. For an in-game display, request a summary when entering
a sector or changing the map's hovered location, not on every frame.
Use the returned location and scope to discard stale replies. Fetch the
universe summary on demand; it reads more database records.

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
