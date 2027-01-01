# Account HTTP API

The optional website API uses Linux::Event::HTTP 0.005 or later. It uses
the same event loop and database worker as the game server. It never
accepts game RPCs.

The API is off by default. Enable it for local development:

```sh
perl bin/skynet-server --web-port 8080
```

It binds only to 127.0.0.1. The expected public origin is
`https://skynet.intergalactic-trade.org`. Use `--web-origin https://skynet.test`
for a separate test origin. This is not a public HTTPS listener. Never
forward its port directly to the internet.

During development, use disposable accounts and a disposable database.
Do not send real passwords over plain HTTP.

## Account website

The same listener serves the account page at `/`, with two fixed assets at
`/assets/account.css` and `/assets/account.js`. The assets are part of the
Perl modules, so no extra web framework, build step or runtime package is
needed. The page requires JavaScript and uses only the same-origin API
below. It does not load external resources. The content security policy
blocks inline scripts, framing and native form submission.

Through a trusted HTTPS proxy, open the configured website origin in a
browser. Use **Create an account** to choose a website login and a
separate game login. Sign in with the website password, review the player
ID and both usernames, then use **Change game credentials** to replace
the game login. The website password and player ID do not change.
Sign out when finished. Never enter the website password in the game.
The signed-in console has **Account**, **Characters**, **Alliance**, and
**Settings** views. The **Characters** page lists all characters
linked to the signed-in account, including offline characters. Their
names and guild tags use native faction colors when known. If appearance
data has not been reported yet, the faction is marked as unknown.
Select any character in the list or the shared selector to see its
current alliance and role. If the list is empty,
log in through the game plugin using that account and refresh the list.
Selection lasts while the page is open. The console does not sign in to
the game or change the selected character in the game plugin.

To create an alliance, select a linked character without an alliance,
open **Alliance**, enter a unique name and choose **Create alliance**.
That character becomes the administrator. A character already in an
alliance cannot create another one. Characters do not need to be online.
If the game is connected, its server-side membership is updated too.
An administrator or member with invitation permission can use **Invite
a character** to find an exact character name and send an invitation.
If several characters have the same name, choose the correct character
ID. You can invite characters who belong to another alliance, but not
members of your own. Every character can view and decline pending
invitations. An allied character must leave their current alliance
before accepting; the invitation remains available after leaving.
Accepting joins that alliance, grants the usual member permissions,
and clears the character's remaining invitations.

The **Members** list is available to every member of an alliance. Regular
members can leave using **Leave alliance**. Only the administrator can
remove another member. Both actions ask for confirmation. The
administrator can choose **Transfer administration** beside another
member and confirm the change. The former administrator becomes a regular
member with the default permissions and may then leave. The new
administrator gains full authority. The alliance, its data, and pending
invitations stay intact. Leaving or removal clears the affected
character's alliance permissions. All three actions update connected
game sessions.

Administrators can select **Permissions** beside a regular member.
Check or uncheck a permission to grant or revoke it immediately. The
checklist reflects the supported permissions from the server.
Administrator permissions are implicit and cannot be edited. Regular
members can view their own effective permissions but cannot change them.
Open **Settings** to change plugin preferences. The account settings
apply to all of your characters and are available even before you link a
character. Choose a character from the selector to edit its own settings.
Check or uncheck a preference to save it immediately. The website reads
the saved values back from the server. If a change cannot be confirmed,
the page reloads the current values or asks you to refresh. Connected
game plugins refresh their settings automatically. Chat and
target-standing displays that use the preferences are still in development.

A Skynet administrator has an extra **Administration** view with a list
of registered accounts, player IDs, both usernames and Skynet roles.
This is independent of the character selector and alliance membership.
Use **Refresh accounts** to reload the list. If access is revoked, the
next refresh or navigation removes the administration view and its data.
An expired session returns to sign-in. Administrator grants and revocations
still use the local operator tool. Under **Characters**, an administrator
can link an unlinked legacy record to its original VO character ID.
Check the character name, owner and Skynet ID before confirming. The
link cannot be overwritten or assigned to multiple records. Public game
login uses the permanent VO ID. The plugin command `/skynet account character`
shows the current ID; confirm it belongs to the original character before
linking. The character selector includes the VO ID when linked.

Use **Forgot password?** to recover the website password with a verified
email address. The game password and game sessions do not change.

The page clears password fields after sending a request and does not
save credentials or session tokens in web storage. Your browser may offer
to save passwords; take care to keep the two logins separate. If a
request times out during a credential change, check account details
before retrying. A username alone cannot confirm which password is active.

For a local smoke test without a proxy, use disposable data only:

```sh
perl bin/skynet-server --web-port 8080 --web-origin https://skynet.test --database /tmp/skynet-web-test.sqlite3
```

In another terminal, fetch the static page through loopback with test
proxy headers:

```sh
curl -i -H 'Host: skynet.test' -H 'X-Forwarded-Proto: https' \
  -H 'X-Real-IP: 127.0.0.1' http://127.0.0.1:8080/
```

This tests only the page response, not browser login. A real browser needs
the configured HTTPS origin and trusted proxy for the secure cookie.

Run `node tools/test-web-settings.cjs` to test settings and administration
page behavior with a simulated DOM and API. It uses only Node's built-in modules and
Perl to load the actual website assets.

An optional browser smoke test uses Node.js, Playwright and Chromium
(install these separately in your development environment).
From the repository root, run `node tools/test-web-pages.cjs`. To use an
existing Chromium binary, set `SKYNET_CHROMIUM` to its path. The test
uses mock API responses; the Perl integration test exercises the real
HTTP API. Neither Node nor Chromium is required to run Skynet itself.

## Proxy contract

The future trusted HTTPS reverse proxy must preserve the expected Host
header and overwrite (not append to) X-Forwarded-Proto with `https` and
X-Real-IP with the actual client IP address. Reject direct public access
to the loopback listener. Do not trust client-supplied forwarding headers.
The proxy must enforce HTTPS, connection and request timeouts, body limits,
and safe logs. A caller on the same machine can imitate the proxy, so the
VPS itself must be trusted.

All POST requests must have the exact configured Origin header,
`X-Skynet-CSRF: 1` and Content-Type `application/json`. The custom header
and exact Origin check stop cross-origin browser writes. The API does not
allow CORS. Requests use exact paths without query strings.

## Routes

| Method | Path | JSON fields |
| --- | --- | --- |
| POST | /api/account/register | web_username, web_password, game_username, game_password, email |
| POST | /api/account/login | username, password (website credentials) |
| GET | /api/account | None |
| GET | /api/account/characters | None |
| GET | /api/admin/accounts | None (Skynet administrator only) |
| POST | /api/admin/character-link | character_id, vo_character_id (Skynet administrator only) |
| POST | /api/admin/character-remove | character_id (Skynet administrator only) |
| POST | /api/settings/get | Optional character_id |
| POST | /api/settings/set | name, value, optional character_id |
| POST | /api/alliance/create | character_id, name |
| POST | /api/alliance/status | character_id |
| POST | /api/alliance/find-character | character_id, name |
| POST | /api/alliance/invite | character_id, target_character_id |
| POST | /api/alliance/invitations | character_id |
| POST | /api/alliance/accept | character_id, invitation_id |
| POST | /api/alliance/decline | character_id, invitation_id |
| POST | /api/alliance/leave | character_id |
| POST | /api/alliance/remove | character_id, target_character_id |
| POST | /api/alliance/transfer | character_id, target_character_id |
| POST | /api/alliance/disband | character_id, alliance_id, disposition |
| POST | /api/alliance/contribute-public | character_id, alliance_id |
| POST | /api/alliance/contribution-list | character_id, alliance_id |
| POST | /api/alliance/contribution-offer | character_id, alliance_id, name |
| POST | /api/alliance/contribution-accept | character_id, alliance_id, offer_id |
| POST | /api/alliance/contribution-decline | character_id, alliance_id, offer_id |
| POST | /api/alliance/contribution-cancel | character_id, alliance_id, offer_id |
| POST | /api/alliance/permission-grant | character_id, target_character_id, permission |
| POST | /api/alliance/permission-revoke | character_id, target_character_id, permission |
| POST | /api/account/game-credentials | web_password, game_username, game_password |
| POST | /api/account/email | email, web_password |
| POST | /api/account/email/verify | token |
| POST | /api/account/password/request | username, email |
| POST | /api/account/password/reset | token, web_password |
| POST | /api/account/logout | Empty object |

Replies contain `ok` and either `result` or `error` (logout only needs
`ok`). Signup returns HTTP 201 on success and does not log in. Signup and email
requests return `verification_queued` (1 when a mail job was started, 0
when it could not be queued). This does not confirm delivery. Account
details include `email` (verified) and `pending_email`, each null if absent.
They also include `is_admin` (0 or 1), the current website account's
service-wide administrator privilege.

`GET /api/admin/accounts` requires a website session. The database checks
the administrator privilege on each request, including sessions issued
before a grant or revocation. Missing sessions receive HTTP 401; ordinary
players (including alliance administrators) receive HTTP 403. No game
connection can use this operation. Its result contains `accounts` and
`characters` arrays. Each character has its Skynet ID, owner player ID,
name, optional VO ID and `retired_at` (Unix seconds for a previously retired record, or null for an active character). Unlinked records have a null VO ID.

```json
{"ok":1,"result":{"accounts":[{"player_id":1,"web_username":"Owner","game_username":"Pilot","is_admin":1}],"characters":[{"id":10,"player_id":1,"name":"Pilot","vo_character_id":null,"retired_at":null}]}}
```

`POST /api/admin/character-link` accepts the existing Skynet
`character_id` and the original `vo_character_id` (positive decimal
integers of up to 15 digits). The worker checks the live global role,
target record and uniqueness in a transaction. A success returns
`{"ok":1,"result":{}}`. The same link may be repeated; a different
existing link or a VO ID already used by another record returns HTTP 409.
A missing character returns 404; ordinary logged-in players receive 403.
No request can specify the administrator's account ID. This records an
explicit administrator link, not VO-provided proof of identity.

`POST /api/admin/character-remove` accepts only the existing Skynet
`character_id`. It requires a live website session, CSRF header and
the current global administrator role. Success returns
`{"ok":1,"result":{}}`. Removal permanently deletes that character,
its saved character settings, alliance grants, membership and
invitations sent or received. If a character still administers an
alliance, removal returns 409 until leadership is transferred. A missing
record returns 404; ordinary players receive 403. A pending membership
change returns 409. The server ends affected game sessions on confirmed
or uncertain settlement, even if the HTTP caller timed out. Refresh
the list before retrying an unconfirmed removal. Running the plugin
again with the same VO ID creates a new record with a new Skynet ID.
Previously retired records can be removed using this same operation.

Game-only development accounts have a null `web_username` and
`is_admin: 0`. No email addresses, password hashes, tokens or other private
credentials are returned. Grant and revoke operations are local-only;
use the operator tool documented in the README.
The character list requires a website session and returns only active characters
linked to that player. It takes no player ID or character ID from the
browser. Its result contains a `characters` array, for example:

```json
{"ok":1,"result":{"characters":[{"id":11,"name":"Pilot","vo_character_id":12345,"alliance_id":5,"alliance_name":"ITO","alliance_role":"administrator"}]}}
```

When known, character records also include optional `faction_id`
and `guild_tag`. The same fields appear in alliance rosters, name
search results and administrator character lists. Invitation records
include `invited_by_faction_id` and `invited_by_guild_tag` when known.
The website colors the name and optional guild tag using fixed VO
colors. Existing characters gain these fields when they next log in
through the updated game plugin; no website action is needed.


The role is `administrator` or `member`. All three alliance fields are
null for a character without an alliance. A new account has an empty
array. The browser's selected character is not proof of ownership or
permission for changes; those checks are made by the server.

Alliance creation requires the website session and the same POST policy
as account changes. Supply the selected character ID and a nonblank
alliance name of at most 64 characters. The server checks character
ownership and uses the same transaction as the game RPC. Success is
HTTP 201, for example:

```json
{"ok":1,"result":{"alliance":{"id":5,"name":"ITO","admin_character_id":11,"role":"administrator"}}}
```

Invalid fields return 400, an unavailable or foreign character returns
404, and an existing alliance membership, duplicate name or pending
membership change returns 409. A 503 may mean the result is not known.
Refresh the character list before retrying. Creation keeps the current
website session and does not require the game to be connected.

Invitation routes use the same website session and same-origin POST
policy, including the read-only status, lookup and invitation list
requests. Every operation checks ownership of the selected character.
Status gives the current alliance and effective permissions, or null
when unallied. It also returns a `members` array with each member's
`id`, `name` and `role` (empty when unallied). When the selected
character is the administrator, each row also contains the member's
`permissions` array. Other members receive only their own effective
permissions in `alliance.permissions`. Lookup returns exact-name matches with only character
IDs and names. Sending an invitation requires invitation permission
and a target outside the sender's alliance; success returns HTTP 201 with the invitation
ID, target character ID and alliance ID. Invitations lists only those
addressed to the selected character (ID, alliance ID and name, inviter
name), even if the character belongs to an alliance. Accept and decline
require the invitation ID addressed to that character. Accept requires
the character to have no current alliance; decline works regardless of
membership. Accept returns the joined alliance; decline returns an empty
result. Missing permission returns 403; unknown or inaccessible
characters or invitations return 404; duplicate invitations or existing
memberships return 409. Refresh after an uncertain result.

Leave and remove return HTTP 200 with an empty result. Leave requires
a regular member; removal requires the administrator of the target's
alliance. The server checks the caller and target before pausing live
membership, then rechecks authority in the existing worker transaction.
Missing administrator permission returns 403, a target outside the
alliance returns 404, and an attempt to leave or remove the administrator
returns 409. The administrator cannot remove themselves.

Transfer requires the current administrator and another member of the
same alliance. It returns HTTP 200 with an empty result, 403 for a
non-administrator, 404 for an unrelated target, or 409 for self-transfer
or a pending membership change. Both affected characters' live
membership and standing access are refreshed when the worker settles.
Transfer is available only through the authenticated website API.

### Asteroid contributions and disbanding

These actions are available only through the authenticated website API.
All require ownership of the selected character, current alliance
administration, and the ID of the alliance shown when the action was
confirmed. A stale alliance ID returns 409.

Contribute-public copies missing private scans into the public collection
and returns HTTP 200 with a numeric `copied` count. Existing records in
either collection are not overwritten.

Contribution-offer takes the receiving alliance's exact name and returns
HTTP 200 with an empty result. It does not copy data. Contribution-list
returns `offers`, with each entry containing `id`, `source_name`,
`target_name`, `state` (pending, accepted, declined or cancelled),
`direction` (incoming or outgoing), and `copied`. Only administrators
of the two alliances can see an offer.

Contribution-accept requires the receiving administrator. It copies
missing scans from the sending alliance's current collection and returns
the `copied` count. Contribution-decline requires the receiver;
contribution-cancel requires the sender. Both return empty results.
A non-administrator gets 403, an unknown or inaccessible offer or
target gets 404, and a duplicate pending offer gets 409.

Disband requires a sole-member alliance and `disposition` of
`public` or `discard`. Pending incoming or outgoing offers must be
resolved first; other members or pending offers cause 409. Public copies
missing scans before the private records are removed. Discard does not
copy any data. Both return HTTP 200 with the `copied` count and clear
the live character's alliance membership. The alliance's standings,
warranties, invitations, grants and offers are deleted. Existing public
data, copied data in other alliances, and the character are retained.


Permission grant and revoke use the same fields and rules as the
[game alliance API](api.md#alliancepermission_grant). Only the
administrator may change a regular member's permissions. Success is
HTTP 200 with an empty result. An unknown permission returns 400;
an unauthorized caller returns 403; a target outside the alliance
returns 404; attempting to edit implicit administrator rights returns
409. Refresh status after a write, including an uncertain result.
Standing and warranty permission changes invalidate affected clients'
cached access on confirmation or uncertain completion.

### Plugin settings API

Both settings routes require an authenticated website session and the
usual same-origin JSON request headers. No browser-supplied player ID
is accepted. Omit `character_id` to read or save account preferences.
Include an owned character ID to read both scopes or to change one
character preference. A null or invalid ID is not account scope.

`POST /api/settings/get` accepts an empty object or a character ID. For
example, sending `{"character_id":12}` returns:

```json
{"ok":1,"result":{"character_id":12,"account":{"show_public_chat":1,"show_alliance_chat":1},"character":{"show_target_standing":1}}}
```

With an empty request, `character_id` and `character` in the result
are null. Account preferences are available even before a character is
linked to the account.

`POST /api/settings/set` changes one preference. Send
`{"name":"show_public_chat","value":0}` for an account setting, or
`{"character_id":12,"name":"show_target_standing","value":0}` for
a character setting. Values must be 0 or 1 (JSON false and true also
work). Success returns HTTP 200 with an empty result. Unknown or
wrong-scope settings and invalid values return 400; characters not
owned by the player return 404. Refresh after an uncertain result.

The initial preference names and defaults are in the
[plugin settings reference](api.md#plugin-settings). The Settings view
uses these routes. Preferences are not
permissions, and local connection settings and credentials cannot be
saved through these routes.

Changing email requires a website session and current website password.
Verification is a same-origin POST with a one-use 24-hour token. It returns
no account details or session cookie. Password reset requests return an
identical empty success result whether the username and verified email
match or not. Reset uses a one-use 30-minute token. A successful reset
changes only the website password, cancels pending email changes and
revokes existing website sessions for that account. It issues no session
cookie. A used, invalid or expired reset link returns HTTP 410.
Login and game credential changes place a website session token only in
the Set-Cookie header; it is never in the JSON body. The
`__Host-skynet_session` cookie is Secure, HttpOnly, SameSite=Strict and
has Path=/ with no Domain. Logging out removes the session and expires
the cookie. Each successful game credential change replaces the website cookie
and closes old game sessions for that player.

HTTP 401 means login is required or credentials were rejected; 403
means an unauthorized request; 409 means a credential conflict; 429
means a rate limit. A 503 on a change can mean that the result is not
yet known. Read account details before retrying the change.

## Limits

The HTTP engine caps buffered bodies and request headers at 8 KiB each
and accepts at most 32 header fields. The application rejects non-JSON
writes and compressed request bodies.

Fixed-window limits are per server process:

| Requests | Limit |
| --- | --- |
| All API requests | 240/minute overall, 60/minute per IP |
| Signup, login, credential changes, email and reset requests combined | 40/minute overall |
| Login | 10/minute per IP, 8/minute per website username (case-insensitive) |
| Signup | 3 per 10 minutes per IP |
| Credential changes | 5/minute per IP and 5/minute per website session |
| Email requests | 3 per 10 minutes per IP and per website session |
| Password reset requests | 3 per 10 minutes per IP and per website username |
| Password reset submissions | 5/minute per IP |

IPv6 limits use the /64 prefix. The rate table is bounded to 4,096 keys
and fails closed when full. Limits reset when the server restarts. These
are small-community development defaults; tune them after load tests.

## Remaining work

Configure real HTTPS on the VPS and test the website through that proxy.
Test the proxy's header replacement and
timeouts as well as cookie behavior in a browser. Public game login is
supported for website-linked accounts. The game connection is separate
from HTTPS and is not encrypted.
