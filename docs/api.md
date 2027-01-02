# Skynet client API

This is the wire protocol used by both the desktop client and the future
Vendetta Online (VO) plugin. It describes the RPCs and events that the
server supports today, not a list of planned features.

- [Connection and message format](#connection-and-message-format)
- [System](#system)
- [Accounts and characters](#accounts-and-characters)
- [Alliances](#alliances)
- [Chat](#chat)
- [Presence and sightings](#presence-and-sightings)
- [Asteroids](#asteroids)

## Connection and message format

Connect to the server over TCP. The default address is `127.0.0.1:6736`.
For local testing, start the server with `perl bin/skynet-server` and
run `perl tools/skynet-ping` in another terminal.

Each message uses U32BE framing: a four-byte unsigned big-endian length
(network byte order), followed by exactly that many UTF-8 JSON bytes.
The length counts the payload only, not the four header bytes. There
is no delimiter. A TCP read may contain part of a header, part of a
payload, or several messages. Wait for the entire frame before decoding.

The JSON examples below show only the payload. For example,
`{"action":"system.ping"}` is 24 bytes and starts with the header
`00 00 00 18` in hexadecimal. Do not send the hexadecimal text itself.
Old newline-delimited clients are not compatible with this wire format;
update the server and all clients together.

The object must have an `action` field naming the RPC. Other fields
depend on the action. For example:

```json
{"action":"system.ping"}
```

The reply:

```json
{"action":"system.pong"}
```

- The maximum payload size is 65,536 bytes in either direction,
  excluding the four-byte prefix. A larger incoming length closes
  that connection immediately. Oversized outgoing messages are rejected.
- Invalid JSON, non-object JSON and unknown actions are ignored. They
  do not produce an error reply.
- JSON object field order does not matter. The JSON parser allows up to
  32 levels of nesting. JSON whitespace between values can include
  newlines; literal newlines inside strings must still be escaped.

### Replies and errors

Most RPCs reply with the request's action name followed by `_result`.
An `ok` value of 1 means success. An `ok` value of 0 means failure, with
an `error` string. For example:

```json
{"action":"account.character_select_result","ok":0,"error":"Login required"}
```

Check `ok` before reading result fields. Treat the error text as a
message for the user, not as a stable error code. System ping and
database ping have their own response names, listed below.

Example IDs and data values are illustrative.

The server can also send events without a request, such as
`chat.message` or `sighting.reported`. RPCs use asynchronous database requests, so replies
are not guaranteed to arrive in request order. Route incoming messages
by their `action` field. There is no client request ID or sequence
number in the current protocol. If you must match a reply to its
request, wait for the reply before sending another request of the same
action. Use a timeout and handle disconnects. Do not blindly retry an
operation that may already have changed the database.

Account and alliance database operations and scan submissions allow
only one identity request in flight on a connection. Wait for its result before
sending the next such request. Logout can invalidate a pending
identity reply.

### Account security

The game server uses plain TCP, not TLS. When it listens on a public
address, only accounts linked to a website login may authenticate. The
existing character and alliance permission checks apply to all players.
Public asteroid searches and system.ping do not require login.

Account registration and test diagnostics on the game port are limited
to listeners on `127.0.0.1` or `::1`. Remote login is limited to
10 attempts per username and 60 attempts total per 60-second window.

Use a different game password from your website password, your VO
password, and any other service. The game connection is not encrypted:
someone who intercepts it can read game credentials and messages.
The game character identity is not yet verified by VO.

Account login and registration on this connection use game credentials
only. Website credentials have a separate database login. There is no
website signup, login or credential-change RPC on the game connection.
The private server method for changing game credentials disconnects all of
that player's game and desktop sessions on success. Clients must reconnect
using the new game credentials. The private website backend uses a separate
session token that the game connection never receives. Account management
uses the separate HTTPS website.

The server holds the account and selected character on each connection.
Do not send a claimed sender identity, account ID, alliance ID or
permissions to authorize an action. The server checks its own state.

## System

No login is required for system.ping. The database ping and counter
operations are local development tests, only available on loopback listeners.

### system.ping

Test the connection. No parameters.

```json
{"action":"system.ping"}
```

```json
{"action":"system.pong"}
```

This reply has no `ok` field.

### system.database_ping

Test communication with the database worker. No parameters.

```json
{"action":"system.database_ping"}
```

```json
{"action":"system.database_pong","ok":1}
```

On failure, the same reply action contains `ok: 0` and `error`.

### system.counter_read

Read the persistent test counter. No parameters.

```json
{"action":"system.counter_read"}
```

```json
{"action":"system.counter_read_result","ok":1,"value":42}
```

### system.counter_increment

Increase the persistent test counter by one. No parameters.

```json
{"action":"system.counter_increment"}
```

```json
{"action":"system.counter_increment_result","ok":1,"value":43}
```

The counter is shared across connections and keeps its value when
the server restarts.

## Accounts and characters

A player is the Skynet account.
A character is a VO character linked to that account. A player may have
multiple characters, each with its own alliance membership. The same
account can log in on multiple connections at once.

The player identity has `id` and `username`. The character identity
has `id`, `player_id` (its owner's Skynet ID), and `name`. Linked
characters also include `vo_character_id`, the permanent ID supplied
by the game. The other IDs are assigned by Skynet. The current character
is `null` when none is selected.

### account.register

Create a test account and log in immediately on a loopback listener.
Players on public listeners must register on the HTTPS website instead.
You must not already be logged in.

| Field | Meaning |
| --- | --- |
| `username` | 3-32 ASCII letters, digits or underscores; unique without regard to ASCII case |
| `password` | Nonempty test password |

```json
{"action":"account.register","username":"TestPlayer","password":"test"}
```

```json
{"action":"account.register_result","ok":1,"player":{"id":1,"username":"TestPlayer"},"character":null}
```

Passwords are stored as salted Argon2id hashes and are never included
in responses. Registration does not create a game character.

### Character appearance fields

When known, `faction_id` and `guild_tag` are included with character
records in login, status, character list, alliance roster and name
search results. Invitations use `invited_by_faction_id` and
`invited_by_guild_tag` for the inviter. Live chat sender, presence and
sighting observer identities also include these optional fields.
The sighted target's appearance is not supplied by this API yet.
Unknown fields are omitted. An empty guild tag means no guild.
VO's player faction colors are Itani `6080FF`, Serco `FF2020`
and UIT `C0C000` (native values checked in game).
No arbitrary display color is accepted or stored by the server.

### account.login

Log in on this connection. You must not already be logged in. Supply
the game username and game password. On a public listener the account
must also have website credentials and the game password must be at most
256 characters. Never send website credentials here.

Public game login requires both `character_name` (the nonempty current
name from VO) and `vo_character_id` (a positive integer at most
999999999999999). Skynet does not impose its own character naming rules.
The plugin obtains the ID with `GetCharacterID()`.

The game client may also send optional `faction_id` (1 Itani, 2 Serco,
3 UIT) and `guild_tag` (up to 32 UTF-8 bytes, no controls or square
brackets). These fields are supplied by VO and are cosmetic, not proof
of VO identity or alliance membership. Only a successful authenticated
VO-ID login can update the character's stored appearance. Missing or
invalid fields are ignored; an empty guild tag explicitly clears the
stored tag. An older client can still log in without these fields.
Faction colors are chosen by the display layer from the numeric ID,
not accepted as arbitrary colors from clients.

A game login:

```json
{"action":"account.login","username":"TestPlayer","password":"test","character_name":"My Pilot","vo_character_id":12345,"faction_id":3,"guild_tag":"ITO"}
```

```json
{"action":"account.login_result","ok":1,"player":{"id":1,"username":"TestPlayer"},"character":{"id":10,"player_id":1,"name":"My Pilot","vo_character_id":12345,"faction_id":3,"guild_tag":"ITO"}}
```

After checking the password, Skynet finds the character by its VO ID or
creates a new Skynet record. A known ID on the same account keeps the
same Skynet ID, alliance and settings even if the name changes. An ID
linked to another account is denied. A previously retired character is denied with
`Character is retired` until a website administrator removes the old record.
After removal, a login with the same VO ID creates a fresh Skynet record.
An unknown ID with the same name
as an unlinked record on the account is denied until an administrator
confirms the original ID. An unknown ID sharing a name with an already
linked character gets a separate record. The game session cannot switch
characters. A client-supplied ID is not proof of VO ownership.

Loopback development listeners also allow name-only logins for unlinked
test characters and account-only logins that omit both character fields.
These forms are not allowed on public listeners. An account-only test login:

```json
{"action":"account.login","username":"TestPlayer","password":"test"}
```

The reply has the same format, with `character: null`. A loopback
account-only test session can list and select characters after login.

### account.logout

Clear the identity on this connection only. No parameters. This can
also be sent when not logged in.

```json
{"action":"account.logout"}
```

```json
{"action":"account.logout_result","ok":1}
```

Other connections, accounts, and saved characters are unaffected.
A pending identity reply may be discarded.

### account.status

Get the connection's current identity. No login or parameters required.

```json
{"action":"account.status"}
```

```json
{"action":"account.status_result","ok":1,"player":null,"character":null}
```

When logged in, `player` contains the player identity and `character`
contains the selected character identity, if any.

### account.character_list

List the logged-in player's own characters. No parameters. Login required.

```json
{"action":"account.character_list"}
```

```json
{"action":"account.character_list_result","ok":1,"characters":[{"id":10,"player_id":1,"name":"My Pilot"}]}
```

An empty account returns an empty `characters` array.

### account.character_select

Select a character owned by the logged-in account. This is for
loopback account-only test sessions (login without both character fields),
not game sessions.

Required `character_id`: a positive Skynet character ID from
`account.character_list`.

```json
{"action":"account.character_select","character_id":10}
```

```json
{"action":"account.character_select_result","ok":1,"character":{"id":10,"player_id":1,"name":"My Pilot"}}
```

Selecting a character does not affect any other connection. A game
session must log out and log in again to change characters.

## Alliances

All alliance RPCs require a logged-in account with a selected character
and are local-development only. A character can be a member of one
alliance at a time, or none. An alliance does not need to match an
in-game guild.

### Alliance permissions

The creator becomes the administrator. The administrator can invite,
remove members, and grant or revoke any supported permission for regular
members of the same alliance.

| Permission | Allows | Regular member default |
| --- | --- | --- |
| `invite` | Invite other characters | No |
| `asteroid_read` | Read the character's own alliance asteroid data | Yes |
| `asteroid_write` | Submit scans that create or update the character's own alliance asteroid data | Yes |
| `presence_read` | View online game characters and locations in the character's alliance | Yes |
| `sighting_report` | Report game sightings to the character's alliance | Yes |
| `sighting_receive` | Receive game sightings from the character's alliance | Yes |
| `standing_read` | Read and receive alliance character standings and warranties | Yes |
| `standing_write` | Assign and remove alliance character standings | No |
| `warranty_write` | Grant, extend and revoke alliance warranties | No |

Administrators have all supported permissions without explicit grants. All
members can use alliance chat. A grant belongs to the character's
membership, not to the player's account. Leaving or being removed
clears all grants for that membership; rejoining gives only the default
permissions. Existing invitations remain valid after the sender's invite
permission is revoked.

### Alliance status result

Several alliance actions return the same status fields, with their own
result action name. The `alliance` object contains `id`, `name`,
`admin_character_id`, the requesting character's `role` and effective
`permissions`. The `members` array contains each member's character
`id`, `name`, `role` and effective `permissions`. The role is either
`administrator` or `member`.

A character with no alliance gets `alliance: null` and `members: []`.
The server does not currently push roster changes to clients. Refresh
status after another connection changes membership or permissions. The
server checks its own membership and permissions, not the client's
displayed status.

### alliance.status

Get the selected character's current alliance and member list.
No additional parameters.

```json
{"action":"alliance.status"}
```

```json
{"action":"alliance.status_result","ok":1,"alliance":{"id":5,"name":"Example Alliance","admin_character_id":10,"role":"administrator","permissions":["asteroid_read","asteroid_write","invite","presence_read","sighting_receive","sighting_report","standing_read","standing_write","warranty_write"]},"members":[{"id":10,"name":"My Pilot","role":"administrator","permissions":["asteroid_read","asteroid_write","invite","presence_read","sighting_receive","sighting_report","standing_read","standing_write","warranty_write"]},{"id":11,"name":"Other Pilot","role":"member","permissions":["asteroid_read","asteroid_write","presence_read","sighting_receive","sighting_report","standing_read"]}]}
```

### alliance.create

Create an alliance as the selected character. The character must not
already have an alliance.

Required `name`: nonblank, up to 64 characters, unique without regard
to ASCII case.

```json
{"action":"alliance.create","name":"Example Alliance"}
```

Reply: `alliance.create_result` with the [alliance status fields](#alliance-status-result).
The creator is now the administrator. Other outstanding invitations
for the creator are cleared.

### alliance.find_character

Find characters by exact name (ignoring ASCII case). This is useful
for finding a Skynet character ID to invite. Membership is not required.

Required `name`: the nonempty character name.

```json
{"action":"alliance.find_character","name":"Other Pilot"}
```

```json
{"action":"alliance.find_character_result","ok":1,"characters":[{"id":11,"name":"Other Pilot"}]}
```

Returns up to 100 active matches, ordered by ID. Previously retired characters are excluded. Multiple records may share a
name, even on the same account. An empty array
means no match. Player account names are not returned.

### alliance.invite

Invite a character who is not a member of the sending alliance. Requires
`invite` permission. The target may already belong to another alliance.
The invitation does not change their membership.

Required `target_character_id`: the character's Skynet ID.

```json
{"action":"alliance.invite","target_character_id":11}
```

```json
{"action":"alliance.invite_result","ok":1,"invitation":{"id":20,"character_id":11,"alliance_id":5}}
```

The recipient must accept the invitation; this call does not make them
a member. A duplicate pending invitation from the same alliance fails,
as does an invitation to a current member of the sending alliance.

### alliance.invitations

List invitations addressed to the selected character, including while
the character belongs to an alliance. No parameters.

```json
{"action":"alliance.invitations"}
```

```json
{"action":"alliance.invitations_result","ok":1,"invitations":[{"id":20,"alliance_id":5,"alliance_name":"Example Alliance","invited_by":"My Pilot"}]}
```

`invited_by` is a character name, not an ID. The recipient can use
`id` to accept or decline. No pending invitations returns an empty array.

### alliance.accept

Accept an invitation addressed to the selected character. The character
must not already belong to an alliance. An allied recipient can decline
or keep the invitation and accept after leaving their current alliance.
A failed acceptance or leaving an alliance does not delete the invitation.

Required `invitation_id`: the ID from `alliance.invitations`.

```json
{"action":"alliance.accept","invitation_id":20}
```

Reply: `alliance.accept_result` with the [alliance status fields](#alliance-status-result).
Joining gives the default member permissions and clears the character's
other pending invitations.

### alliance.decline

Decline an invitation addressed to the selected character, whether or not
they belong to an alliance.

Required `invitation_id`: the ID from `alliance.invitations`.

```json
{"action":"alliance.decline","invitation_id":20}
```

```json
{"action":"alliance.decline_result","ok":1}
```

Only the chosen invitation is removed.

### alliance.leave

Leave the selected character's current alliance. Regular members only;
an administrator must first transfer administration to another member
through the [account website](web-http.md#account-website), or disband
there if they are the sole member. Disbanding and asteroid contributions
are website-only operations. No parameters for the regular leave action.

```json
{"action":"alliance.leave"}
```

```json
{"action":"alliance.leave_result","ok":1,"alliance":null,"members":[]}
```

### alliance.remove

Remove another member of the selected character's own alliance.
Administrator only.

Required `target_character_id`: the member's Skynet ID. It cannot be
the administrator's own character ID.

```json
{"action":"alliance.remove","target_character_id":11}
```

Reply: `alliance.remove_result` with the updated
[alliance status fields](#alliance-status-result) for the administrator.

### alliance.permission_grant

Grant a permission to another member of the selected character's own
alliance. Administrator only.

| Required field | Meaning |
| --- | --- |
| `target_character_id` | Member's Skynet character ID |
| `permission` | A supported [permission name](#alliance-permissions) |

```json
{"action":"alliance.permission_grant","target_character_id":11,"permission":"invite"}
```

Reply: `alliance.permission_grant_result` with the updated
[alliance status fields](#alliance-status-result). Granting an existing
permission is harmless.

### alliance.permission_revoke

Remove a named permission from another member of the selected
character's own alliance. Administrator only. Uses the same fields
as `alliance.permission_grant`.

```json
{"action":"alliance.permission_revoke","target_character_id":11,"permission":"asteroid_read"}
```

Reply: `alliance.permission_revoke_result` with the updated
[alliance status fields](#alliance-status-result). Revoking an absent
permission is harmless. Administrators' own permissions are implicit
and cannot be granted or revoked.

## Plugin settings

Settings are preferences, not permissions. They do not change alliance
access or the server's rules. Connection details, automatic connection,
automatic login, and game credentials stay in the local plugin.

The account preferences apply to every character on that account. The
character preferences apply only to that character. All three initial
preferences are enabled by default:

| Scope | Name | Default | Intended client behavior |
|---|---|---|---|
| Account | `show_public_chat` | 1 | Display public Skynet chat |
| Account | `show_alliance_chat` | 1 | Display alliance Skynet chat |
| Character | `show_target_standing` | 1 | Display standing when targeting a character |

Use 0 for off and 1 for on. The current plugin does not yet apply these
preferences. Changes are saved through the [account website API](web-http.md),
not the game port.

### settings.get

Read both scopes for the logged-in game character. This uses the account
and character associated with the connection; the request has no
parameters. Request this after successful game login and when settings
are invalidated. A game client must discard its saved snapshot when it
logs out or disconnects.

```json
{"action":"settings.get"}
```

```json
{"action":"settings.get_result","ok":1,"character_id":12,"account":{"show_public_chat":1,"show_alliance_chat":1},"character":{"show_target_standing":1}}
```

### settings.invalidated

The server sends this event once a website write settles successfully,
or if the outcome is uncertain. It carries no preference values. Account
changes notify all connected characters on that account. Character
changes notify only connections for the selected character.

```json
{"action":"settings.invalidated","scope":"character"}
```

The scope is either `account` or `character`. Request `settings.get`
again to replace the snapshot. If a notification arrives while a read is
pending, read again after the pending reply so a later change is not
missed. If the refresh fails, report that the settings are not current.

## Chat

Chat is local-development only. Sending and receiving chat requires
login and a selected character. Messages are live, not stored on the
server. Offline characters do not receive missed messages.

### chat.send

Send a message as the selected character.

| Required field | Meaning |
| --- | --- |
| `channel` | `public` or `alliance` |
| `text` | Nonblank, 1-512 characters on one line; no control or line-separator characters |

```json
{"action":"chat.send","channel":"public","text":"Hello!"}
```

```json
{"action":"chat.send_result","ok":1}
```

Public chat goes to all connected characters. Alliance chat requires
confirmed alliance membership and goes only to connected characters of
that same alliance. Alliance delivery pauses while a membership change
is in progress. The sender also receives a `chat.message` event.

### chat.message

This is a server event, not an RPC to call. Handle it even while you
are waiting for another reply. For public chat:

```json
{"action":"chat.message","channel":"public","text":"Hello!","sender":{"id":10,"name":"My Pilot"}}
```

For alliance chat, there is also an `alliance_id`:

```json
{"action":"chat.message","channel":"alliance","alliance_id":5,"text":"Hello alliance!","sender":{"id":10,"name":"My Pilot"}}
```

`sender.id` is the character's Skynet ID. Sender information and the
alliance ID come from the server, not the sending client. The same
character may receive the event on multiple active connections. The
sending connection receives the event before its successful
`chat.send_result`.

## Presence and sightings

These RPCs are for alliance intelligence. They require a logged-in
character and use the server's trusted session and membership.
A game session is a login with `character_name`; it does not prove
actual VO identity or location. The game client supports presence.
Player sightings remain a separate feature.

An online character has at least one connected **game** session.
Desktop sessions alone do not count as being online in game.
Presence and sightings are live only; the server does not store them
in SQLite or replay them after a reconnect.

### presence.update

Report the game session's own current sector. A game login is required.
No alliance membership or named permission is needed to report one's
own location; reading it is restricted below.

Required `sector`: positive numeric sector ID (up to 2147483647),
or null when there is no known sector. Send on entering or leaving a
sector, not on every frame.

Optional `sector_faction_id`: a positive numeric faction ID (up to
2147483647) reported by the game for its current sector. Omit it or
send null if unknown. Send it with a known sector only. This value
is for display, not access control. It may arrive in a follow-up
update for the same sector once the game has loaded it. A report
without this field clears the previous faction value.

```json
{"action":"presence.update","sector":5597,"sector_faction_id":3}
```

```json
{"action":"presence.update_result","ok":1,"sector":5597}
```

A character can clear its current location:

```json
{"action":"presence.update","sector":null}
```

The server keeps this value on the requesting connection and records
the update time. Do not supply a character or alliance ID. The location
is cleared when the game session logs out or disconnects. A new game
login starts with an unknown location.

### presence.list

Get the online game characters in the requesting character's own
alliance. Requires `presence_read`. Available to both game and desktop
connections with a confirmed selected character and alliance.
No parameters.

```json
{"action":"presence.list"}
```

```json
{"action":"presence.list_result","ok":1,"alliance_id":5,"characters":[{"id":10,"name":"My Pilot","sector":5597,"sector_name":"Odia M-14","system_id":22,"system_name":"Odia","updated_at":1760000000},{"id":11,"name":"Other Pilot","sector":null,"updated_at":null}]}
```

Each row describes a character that is currently connected in game.
`id` is its Skynet character ID. `name` is the linked game name.
`sector` and `updated_at` (server Unix time in seconds) may be null
if there is no location or report yet. When the sector is known, the
reply includes `sector_name`, `system_id`, and `system_name`.
If the reporting client supplied a sector faction, the row also
includes `sector_faction_id`. A live presence snapshot or delta uses
the same row fields.
Unmapped locations have numeric labels. Characters are ordered by
name, then ID.

More than one game session for the same character produces a single
row. The newest reported location wins; if that session closes,
the other still-connected game session's location is used. A character
stops appearing when its last game session ends. Separate characters
on the same account are independent.

Only the current alliance's online game characters appear, even if
other alliances are online. Unaffiliated viewers, guests, and members
without the reading permission receive an error, not a public roster.
An empty alliance snapshot is a successful empty `characters` array.
The API returns the current snapshot in one reply (no pagination);
if it exceeds the protocol frame limit, the server returns an error.
Request a fresh snapshot when needed rather than on every frame.

### presence.subscribe

Start a live presence subscription for the current game character.
Requires a confirmed alliance and `presence_read`. No parameters.
A successful game login on a server supporting this RPC includes
`presence_live: 1` in its result. Older clients can keep using
`presence.list`; desktop sessions can use that snapshot API too.

```json
{"action":"presence.subscribe"}
```

```json
{"action":"presence.subscribe_result","ok":1,"alliance_id":5,"revision":0,"characters":[{"id":10,"name":"My Pilot","sector":5597,"sector_name":"Odia M-14","system_id":22,"system_name":"Odia","updated_at":1760000000}]}
```

The reply contains the same rows as `presence.list` plus a revision.
Replace the local roster with this snapshot. The server checks the
permission before installing the subscription. Repeating the request
replaces the subscription. Logout or disconnect ends it.

The server sends changes only to subscribed characters with confirmed
access to the alliance. There is no polling, and no separate database
query for each location change.

### presence.changed

A character came online, changed its reported location, or went offline.
The revision increases by one for each changed row in this subscription's
alliance roster. Apply only a matching alliance and the next revision.
Use the character ID as the row key. A gap requires a fresh subscription
snapshot; discard the old roster until a new snapshot arrives.

```json
{"action":"presence.changed","alliance_id":5,"revision":1,"character_id":11,"character":{"id":11,"name":"Other Pilot","sector":null,"updated_at":null}}
```

```json
{"action":"presence.changed","alliance_id":5,"revision":2,"character_id":11,"character":null}
```

A null character removes the row. A character whose sector is null is
still online, but its location is unknown. Multiple game connections
for one character are combined in the same way as `presence.list`.

### presence.invalidated

The subscription no longer has confirmed access. Discard the entire
roster immediately, including any pending snapshot from before this
event. This event contains no alliance or location data.

```json
{"action":"presence.invalidated","retry":0}
```

When `retry` is 0, wait for a later invalidation with `retry: 1`.
When it is 1, request a fresh subscription to check access again.

```json
{"action":"presence.invalidated","retry":1}
```

Membership and presence permission changes pause updates while the
database write is pending. A removed or revoked member cannot keep
receiving locations. If the new authorization fails, keep the roster
empty. A later permission or membership change can trigger another
authorization attempt.

### sighting.access

A game login on a server with automatic sightings adds
`sighting_live: 1` to the login result. Servers that support batched
reports also advertise `sighting_batch: 1`. Request both sighting grants
after login. No alliance or character ID is needed in the request.

```json
{"action":"sighting.access"}
```

```json
{"action":"sighting.access_result","ok":1,"alliance_id":5,"can_report":1,"can_receive":0}
```

An unallied game character receives a null alliance ID and two zero
flags. A successful reply is not a permanent grant. The server still
checks permissions on each report and broadcast. Calling this RPC
also starts a watch for access changes, even when both grants are
denied.

### sighting.invalidated

Clear cached sightings and queued reports when this event arrives.
With `retry: 0`, wait for the change to finish before requesting access
again. With `retry: 1`, request fresh access. Membership, credentials
and changes to either sighting permission can invalidate the watch.

```json
{"action":"sighting.invalidated","retry":0}
```

```json
{"action":"sighting.invalidated","retry":1}
```

### sighting.report

Report seeing another game character in the current sector. Requires
a game session, a confirmed alliance, and `sighting_report`.
Report the current sector with `presence.update` first.

| Required field | Meaning |
| --- | --- |
| `name` | Observed game character name; 1-256 characters, nonblank, without control or line-separator characters |
| `sector` | Numeric sector ID matching the game session's last reported sector |

The optional `vo_character_id` field is the observed character's
permanent VO ID (positive integer, up to 15 digits). It is supplied
by the reporting client, not verified by the server. Older clients
can still send reports with only the name and sector.

```json
{"action":"sighting.report","name":"Visiting Pilot","sector":5597,"vo_character_id":12345}
```

```json
{"action":"sighting.report_result","ok":1}
```

The server broadcasts a `sighting.reported` event only to active
connections selecting characters in the reporter's own alliance with
`sighting_receive`. Reporting and receiving grants are independent.
A reporter with the receiving permission receives its own event too,
before the success reply. A success means the report was accepted,
not that another client received it.

The worker checks the sending and receiving permissions on each report.
Membership changes and identity changes can invalidate an outstanding
request. If an identity operation is pending, wait for it to finish
before requesting presence or reporting a sighting. A sighting is a report from a client, not verified knowledge
about the observed character. No Skynet account for that character is
required. Reports are not stored and do not change presence locations.

### sighting.report_batch

The same permission and sector rules as `sighting.report` apply.
Send 1–64 observed players, each with a unique `vo_character_id`
and name. A single invalid contact rejects the whole request.
Optional `faction_id` (1–3) and `guild_tag` (up to 32 characters)
are display hints also accepted by `sighting.report`.

```json
{"action":"sighting.report_batch","sector":5597,"players":[{"vo_character_id":12345,"name":"Visiting Pilot","faction_id":3,"guild_tag":"TAG"},{"vo_character_id":12346,"name":"Another Pilot"}]}
```

```json
{"action":"sighting.report_batch_result","ok":1}
```

The server checks permissions once per batch, then sends the normal
`sighting.reported` event for each contact to authorized receivers.
The game client renews confirmed sightings about every 10 seconds;
receivers drop sightings after 30 seconds without confirmation.

### sighting.reported

This is a server-pushed event, not an RPC to call. Listen for it on a
logged-in game or desktop connection whose selected character is
permitted to receive sightings.

```json
{"action":"sighting.reported","alliance_id":5,"name":"Visiting Pilot","vo_character_id":12345,"sector":5597,"sector_name":"Odia M-14","observer":{"id":10,"name":"My Pilot"},"reported_at":1760000000}
```

`name` is the observed character's name. `vo_character_id`, if
provided in the report, identifies the observed character in VO.
`observer` identifies the
reporting Skynet character, and `reported_at` is the server's Unix
time in seconds when it received the report. The server determines
the alliance, observer and sector label. Optional `faction_id`
and `guild_tag` describe the observed character, not the reporter.
When known, `sector_faction_id` comes from the observer's last
presence report. These fields are display hints, not grants.
This event may arrive while
a client is waiting for an RPC reply. There is no replay or historical
sighting query yet.

## Asteroids

Public asteroid records are available even without an account. The
historical Flyboy data is part of the ordinary public records. Both
searches and summaries follow the same access rules.

### Data visibility

| Request scope | Data returned |
| --- | --- |
| `public` (or omitted) | Public records only |
| `visible` | Public records plus the selected character's own alliance records, if authorized |

The `visible` scope requires a confirmed alliance membership and
the `asteroid_read` permission to include private records. The worker
checks this on every request. Without authorization, a `visible`
request succeeds with public records only. Other characters on the same
account do not share permissions. Never send an alliance ID to choose
another alliance's data.

The reply's `scope` reports the actual scope used. It has
`alliance_id` only when the server authorized `visible` access.
This does not mean that the location necessarily contains private
records. If a public and private record refer to the same sector ID
and object ID, only the public record is used, even when filtering by
ore. An identity or membership change can invalidate a private reply.

### Location filters

Both RPCs accept either of these optional fields. Do not send both.

| Field | Meaning | Examples |
| --- | --- | --- |
| `system` | System name or numeric system ID | `"Odia"`, `22` |
| `sector` | Named grid location or numeric sector ID | `"Odia M-14"`, `5597` |

System names and sector letters are case-insensitive. A system
contains 256 sectors (a 16 by 16 grid, columns A-P and rows 1-16).
Numeric IDs are positive and can represent unmapped locations. A
numeric value in `system` is a system ID, not a sector ID. The search
returns numeric sector IDs; a mapped location can be converted to its
game label, as the desktop client does with `Skynet::Sector`.

### asteroid.search

Search for known asteroids or group matching asteroids by system or
sector. No login required for public data.

| Optional field | Meaning |
| --- | --- |
| `system`, `sector` | [Location filter](#location-filters), at most one |
| `ore` | Exact, case-sensitive ore name (see below) |
| `minimum` | Minimum recorded percentage, 0-100 inclusive; requires an ore; default 0 |
| `group_by` | `asteroid` (default), `system` or `sector` |
| `offset` | Zero-based result offset, integer 0-999999999; default 0 |
| `scope` | `public` (default) or `visible` |

Supported ore names: Aquean, Silicate, Carbonic, Ferric, Ishik,
VanAzek, Xithricite, Lanthanic, Denic, Pyronic, Apicene, Pentric,
Heliocene, Sammic.

An individual asteroid search requires a system, sector or ore.
Group searches can omit all location and ore filters to list
known locations. Do not send empty strings or null for optional
filters; omit the field instead.

**Individual asteroids:**

```json
{"action":"asteroid.search","system":"Odia","ore":"Ferric","minimum":80,"scope":"visible"}
```

Example public-only reply (the character was not authorized for
alliance data in this example):

```json
{"action":"asteroid.search_result","ok":1,"scope":"public","offset":0,"next_offset":null,"asteroids":[{"sector":5597,"object_id":11,"ores":{"Ferric":90,"Aquean":10}}]}
```

Each result has a numeric `sector` and `object_id`, which together
identify a rock, plus an `ores` object containing **all** its recorded
percentages, not only the requested ore. An empty ore object means no
ore data was recorded. An absent ore is not the same as zero percent.

Individual results are sorted by the requested ore percentage
(highest first), then by sector ID and object ID. Without an ore
filter they are sorted by sector and object ID.

**Grouped search:**

Find systems with a rich source of Ferric:

```json
{"action":"asteroid.search","ore":"Ferric","minimum":80,"group_by":"system","scope":"visible"}
```

```json
{"action":"asteroid.search_result","ok":1,"scope":"visible","alliance_id":5,"group_by":"system","offset":0,"next_offset":null,"groups":[{"system_id":22,"name":"Odia","count":422,"best_percentage":100}]}
```

Then narrow the search to sectors in that system:

```json
{"action":"asteroid.search","system":22,"ore":"Ferric","minimum":80,"group_by":"sector","scope":"visible"}
```

```json
{"action":"asteroid.search_result","ok":1,"scope":"visible","alliance_id":5,"group_by":"sector","offset":0,"next_offset":null,"groups":[{"sector":5597,"name":"Odia M-14","count":22,"best_percentage":100}]}
```

Now request individual asteroids in that sector:

```json
{"action":"asteroid.search","sector":5597,"ore":"Ferric","minimum":80,"scope":"visible"}
```

Group rows contain a `name`, the numeric `system_id` or `sector`,
and the `count` of matching asteroids in that location. If an ore filter
is used, `best_percentage` contains the highest matching percentage.
Without an ore filter, that field is absent. The group response has
`groups` and `group_by` instead of `asteroids`. Unmapped locations
use labels such as `System 31` or `Sector 7681`.

Groups are ordered by best percentage (when filtering by ore), then
count, highest first. Ties use the numeric location ID. Counts include
all matching records in the location, not just a page of rocks.

**Pagination:** Both forms return at most 50 results per request.
The reply includes `offset` and `next_offset`. If `next_offset`
is not null, send the same search with that value as `offset`.
An empty `asteroids` or `groups` array is a successful search with no
results. There is no total result count or snapshot across pages.
Changing data or permissions between requests may change the results.

### asteroid.summary

Summarize all recorded ores and known asteroids in one sector, one
system, or across the entire universe. No login required for public
data.

| Optional field | Meaning |
| --- | --- |
| `system`, `sector` | [Location filter](#location-filters), at most one; neither means the universe |
| `scope` | `public` (default) or `visible` |

This RPC does not accept search filters such as `ore` or `minimum`,
or paging/grouping fields. It returns one summary covering the entire
authorized location.

Single sector:

```json
{"action":"asteroid.summary","sector":"Odia M-14","scope":"visible"}
```

Example response, using sample values rather than real database statistics:

```json
{"action":"asteroid.summary_result","ok":1,"scope":"visible","alliance_id":5,"location":{"type":"sector","name":"Odia M-14","sector":5597},"asteroid_count":4,"sector_count":1,"system_count":1,"asteroids_with_ore":3,"asteroids_without_ore":1,"ores":{"Ferric":{"count":3,"min_percentage":20,"max_percentage":90,"average_percentage":63.33}}}
```

Whole system:

```json
{"action":"asteroid.summary","system":"Odia","scope":"visible"}
```

Entire universe:

```json
{"action":"asteroid.summary","scope":"visible"}
```

The reply has these fields in addition to `action`, `ok`, and
the [visibility fields](#data-visibility):

| Field | Meaning |
| --- | --- |
| `location` | Object with `type` and `name`, and numeric location ID when applicable |
| `asteroid_count` | Number of visible recorded asteroids |
| `sector_count` | Number of distinct sectors with visible records |
| `system_count` | Number of distinct systems with visible records |
| `asteroids_with_ore` | Asteroids with at least one recorded ore percentage |
| `asteroids_without_ore` | Known asteroids with no recorded ore percentages |
| `ores` | Object keyed by the recorded ore names |

The location type is `sector` (includes numeric `sector`),
`system` (includes numeric `system_id`), or `universe` (name
`Universe`, no numeric ID). For each ore:

| Field | Meaning |
| --- | --- |
| `count` | Asteroids with a recorded percentage for this ore |
| `min_percentage` | Lowest recorded percentage |
| `max_percentage` | Highest recorded percentage |
| `average_percentage` | Mean of recorded percentages for that ore, rounded to two decimal places |

Missing values are not zero. Only asteroids with a recorded percentage
for an ore contribute to its average. A known rock may contain several
ores, so per-ore counts should not be added to get the asteroid total.
A location with no visible records returns zero counts and an empty
`ores` object. These are statistics over known data, not a count of
all rocks in the game or an estimate of ore mass.

For an in-game display, request a summary on entering a sector or when
the map's hovered location changes, not on every frame. The returned
location identifies which area was summarized. Discard stale results if
the location or selected identity changes. Fetch universe totals on
demand rather than repeatedly polling them.

### asteroid.scan

Submit a full asteroid scan from the game. Requires a local-development
game session: log in with `account.login` and the current
`character_name`. Desktop sessions cannot submit scans, even after
selecting a character. The actual VO plugin is not implemented yet.
The session type is not proof of a genuine in-game scan.

| Required field | Meaning |
| --- | --- |
| `sector` | Positive numeric sector ID from VO (up to 2147483647) |
| `object_id` | Positive numeric asteroid object ID (up to 2147483647) |
| `ores` | Object with the complete set of recorded ore names and their percentages |

Use the exact ore names listed under [search](#asteroidsearch), with
percentages from 0 to 100 inclusive. Values can be fractional. Send
only recorded percentages; omit absent ores. The object must contain
at least one positive percentage. Empty scans, unknown ore names and
invalid percentages are rejected before any data is changed.

The client must send a complete, successful scan, not a partial map
or a failed scan. A syntactically valid partial map cannot be identified
by the server yet. The worker does not normalize or require a total
of exactly 100, since the game scan format and rounding still need
live verification.

```json
{"action":"asteroid.scan","sector":5597,"object_id":42,"ores":{"Ferric":85,"Aquean":15}}
```

If the scan is stored as public data:

```json
{"action":"asteroid.scan_result","ok":1,"sector":5597,"object_id":42,"scope":"public"}
```

If it is stored as alliance data:

```json
{"action":"asteroid.scan_result","ok":1,"sector":5597,"object_id":42,"scope":"alliance","alliance_id":5}
```

The worker chooses the storage scope; the client does not send a
scope, owner or alliance ID. The result scope describes a single
record, not the union of visible records used in searches.

1. If a public record already exists for that sector and object ID,
   update it. Any authenticated game session may update a public record,
   even without the `asteroid_write` alliance permission.
2. Otherwise, if the character belongs to an alliance, update its own
   record if it exists, or add a new one. This requires
   `asteroid_write`. If denied, reject the scan; do not make it public.
3. Otherwise, create a public record for the unaffiliated character's
   scan.

Another alliance may independently discover the same rock; no other
alliance's private records are read out or modified by these writes.
If an unaffiliated character later discovers a private rock publicly,
the public record takes precedence in searches and future scans. The
old private records are retained.

A successful scan replaces the entire stored ore composition with
the supplied map in a single SQLite transaction. The result means the
write was committed. Failed writes roll back. The worker rejects a
scan if the character's membership has changed since it was submitted.
The last accepted scan wins; the initial API does not yet record a
scan timestamp or verify freshness. Wait for the previous scan or
other pending identity operation to complete before sending another
scan on the same connection.

The desktop client intentionally has no manual scan form. Scan tests
use disposable databases, never the imported Flyboy data. See the
[Flyboy import instructions](../tools/flyboy-import/README.md) for
loading public data offline.

## Maintaining this reference

Update this file in the same change as any new or changed client-facing
RPC, event, field or permission. Keep request examples as complete JSON
objects. The API documentation test checks that the implemented RPCs
are listed and that JSON examples parse. The server integration tests
check the actual behavior.

## Character standings

These actions use the authenticated character's current alliance; a supplied
alliance ID or Skynet character ID cannot change the scope. Targets are
identified by their permanent VO character ID (`vo_character_id`, a positive
integer of at most 15 digits), whether or not they have a Skynet account.
A name is only a display label. Two characters with the same name and
different VO IDs have separate records. The same VO ID retains its record
even when its Skynet character is removed and later re-created.

Set and grant requests also require a nonblank display `name` of at most
256 characters. These writes update the stored display name. Get, remove
and revoke use only the ID. Control characters and line separators are not
allowed in names or notes. Notes are optional, at most 512 characters,
and must be plain single-line text. Skynet trusts authorized clients to
supply the correct target ID; the server cannot verify it with VO.

Schema 21 clears the old pre-release name-only standings and warranties.
They cannot safely be assigned to permanent VO IDs by matching names.

The base standing values are `ally`, `neutral` and `kos`. Each record
contains `vo_character_id`, `name`, `standing` and `note`, plus an optional
`warranty_expires_at` server Unix timestamp in whole seconds. A
warranty-only record has `standing: null` and an empty note. A missing
base standing is **unknown**, not neutral. The record itself is null only
when neither field exists. Standings, warranties and their revision survive
a restart. Reading, base standing editing and warranty editing permissions
are independent.

When `warranty_expires_at` is present and greater than the current server
time, the effective standing is protected, regardless of the base standing.
At or after expiration, the base standing applies (or unknown if absent).
Retain the expired timestamp for display and future renewal. An expiry
does not create a database write or a new revision or event. Snapshots and
change events include `server_time` (server Unix seconds). The client can
anchor that timestamp to its local monotonic clock and estimate the remaining
time locally, subject to network delay. No request per target or per second
is needed.

### standing.get

Look up a single character by permanent VO ID. Requires `standing_read`. A character
with neither a standing nor a warranty returns success with `record: null`.

```json
{"action":"standing.get","vo_character_id":123456}
```

```json
{"action":"standing.get_result","ok":1,"alliance_id":5,"revision":2,"server_time":1760000000,"record":{"vo_character_id":123456,"name":"Visiting Pilot","standing":"ally","note":"Mining partner"}}
```

### standing.list

Load the list for a local cache. Requires `standing_read`. Start without
arguments. Each page contains at most 16 records sorted by numeric VO ID, a revision
and a continuation ID (`next_after`, or null on the final page).

```json
{"action":"standing.list"}
```

```json
{"action":"standing.list_result","ok":1,"alliance_id":5,"revision":2,"server_time":1760000000,"records":[{"vo_character_id":123456,"name":"Visiting Pilot","standing":"ally","note":"Mining partner"}],"next_after":null}
```

If `next_after` is not null, pass it as `after` with the returned revision
to request the next page.

```json
{"action":"standing.list","after":123456,"revision":2}
```

A change between pages causes an error ("Standings changed; restart list").
Discard partial results and begin again. Do not use a partial cache for
target lookup. A client should serialize standing requests with other
identity-scoped requests and wait for a reply before requesting another page.

### standing.set

Assign or replace a base standing without changing its warranty. Requires
`standing_write`. Omit the note for
an empty note. Edits to the same VO ID update one record regardless of name.
Editors do not need reading permission, but they receive no private data
unless they can read.

```json
{"action":"standing.set","vo_character_id":123456,"name":"Visiting Pilot","standing":"ally","note":"Mining partner"}
```

```json
{"action":"standing.set_result","ok":1,"alliance_id":5,"revision":2}
```

Each successful edit increments the revision, even if the stored value is
unchanged. A live event may arrive before the result.

### standing.remove

Remove the base standing and its note without changing any warranty.
Requires `standing_write`. If no warranty exists, the record is removed
and the pilot is unknown. Removing an absent standing succeeds, also
advancing the revision.

```json
{"action":"standing.remove","vo_character_id":123456}
```

```json
{"action":"standing.remove_result","ok":1,"alliance_id":5,"revision":3}
```

### standing.changed

The server sends this event after a committed edit to connected,
authenticated characters in the same confirmed alliance that currently
have `standing_read`. Standing and warranty modifications use this same
event. The `record` is null only when the record has neither a base standing
nor a warranty. Use `vo_character_id` as the cache key, including for a null record.

```json
{"action":"standing.changed","alliance_id":5,"revision":3,"server_time":1760000010,"vo_character_id":123456,"record":null}
```

Otherwise, `record` contains the complete new record with any remaining base
standing and warranty. The client may apply
a change to a complete cache only when the revision is exactly one higher
than its current revision. Ignore duplicate/older revisions. For a gap or
a change during paging, drop the incomplete cache and request a fresh list.
Keep caches separate for each active connection and identity.

### standing.invalidated

The server sends this data-free event to sessions that have used the
standing or warranty API when their selected character's standing or warranty
permissions or
membership change (including membership changes on another connection).
An uncertain database write can also trigger invalidation for the alliance.
Clients must clear all cached standing data and recheck membership and
permissions before reloading. Clear the cache on logout, character
selection and disconnection as well.

```json
{"action":"standing.invalidated"}
```

The future game plugin should load the cache after login, and use a local
VO character ID lookup on target selection. If the list is not ready,
do not present a cached standing as current. No per-target server call
is needed once the complete cache is loaded.

### warranty.grant

Grant or extend protection for a VO character ID in the selected character's
alliance. Requires `warranty_write`; reading is not required. Use
`duration_seconds`, a positive integer number of seconds up to 315360000
(ten 365-day years) per grant. The server determines the timestamp, not the
client. An active warranty is extended from its existing expiration; a
new or expired warranty starts from the current server time. The base
standing and note are unchanged, and the display name is refreshed. Skynet does not verify or collect in-game
payments; an authorized editor grants protection after arranging payment.

```json
{"action":"warranty.grant","vo_character_id":123456,"name":"Visiting Pilot","duration_seconds":86400}
```

```json
{"action":"warranty.grant_result","ok":1,"alliance_id":5,"revision":4}
```

Authorized readers receive the complete record as a `standing.changed`
event, which may arrive before the result:

```json
{"action":"standing.changed","alliance_id":5,"revision":4,"server_time":1760000020,"vo_character_id":123456,"record":{"vo_character_id":123456,"name":"Visiting Pilot","standing":null,"note":"","warranty_expires_at":1760086420}}
```

The example grants 24 hours of protection to a character whose base standing
has been removed. An editor without `standing_read` receives the result
but not the private record or expiration time.

A grant adds time on every successful request. If a request times out or
the connection drops before the result, check the current warranty (or ask
an authorized reader to check) before retrying. A lost result does not
prove that the worker failed to commit the grant.

### warranty.revoke

Remove the warranty timestamp, including an expired warranty. Requires
`warranty_write`. The underlying standing and note are unchanged. If there
is no base standing, the record disappears. Revoking an absent warranty
succeeds and advances the revision. Readers receive the same
`standing.changed` event as for other edits.

```json
{"action":"warranty.revoke","vo_character_id":123456}
```

```json
{"action":"warranty.revoke_result","ok":1,"alliance_id":5,"revision":5}
```
