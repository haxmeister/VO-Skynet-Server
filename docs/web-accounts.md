# Website account backend

This is the private account service for the future Skynet website. It runs
in the Skynet main process. It does not itself open a network listener or an SQLite
connection. It uses the existing database worker. The optional
[HTTP adapter](web-http.md) connects browser requests to this backend.

Do not expose these methods on the game RPC interface.

## Internal methods

Get the service with `$server->web_accounts`. All methods except logout
and clearing sessions take a callback. The callback receives a hash with
`ok` and either `result` or `error`. It may run immediately on validation
errors, or later after the worker responds. Do not wait for the worker from
inside event dispatch.

| Method | Arguments | Purpose |
| --- | --- | --- |
| `register` | Fields, callback | Creates a new player with website and game credentials. Does not log in. |
| `login` | Fields, callback | Verifies the website username and password, then issues a website session. |
| `details` | Session token, callback | Returns the session owner's ID, usernames and verified/pending email addresses. |
| `request_email` | Session token, fields, callback | Requires the current website password; sends a new verification link. |
| `verify_email` | Fields, callback | Redeems a one-time email token. Does not log in. |
| `request_password_reset` | Fields, callback | Requests a reset link for a matching website username and verified email. |
| `reset_password` | Fields, callback | Uses a one-time reset token to change only the website password. |
| `change_game_credentials` | Session token, fields, callback | Requires the current website password and changes only game credentials. |
| `logout` | Session token | Ends that website session and returns `{ ok => 1 }`, even if already expired. |
| `clear_sessions` | None | Ends all website sessions when the server stops. |

Registration fields are `web_username`, `web_password`, `game_username`
and `game_password`, plus `email` when the website is enabled. The usernames may match, but the passwords must be
different. New passwords must be 10 to 256 characters long. Usernames
contain 3 to 32 ASCII letters, digits or underscores. These rules do not
change the local-only development game RPC.

Login fields are `username` and `password`, for website credentials only.
A successful login includes a private top-level `session_token` in the
reply, separate from the safe `result` account fields. This is for the
HTTP cookie adapter. Never send a token in the JSON response body,
a URL or a log.

Changing game credentials takes `web_password`, `game_username` and
`game_password`. The player ID always comes from the website session.
Ignore any account ID supplied by the browser. The worker checks the
current website password and applies the change atomically. The server
ends existing game and desktop sessions on success. The requesting
website session also receives a replacement token. Invalidate its old
cookie; if there is no replacement token (for example, the website session
expired during the change), the user must log in again. Do not report a
timed-out write as a confirmed failure; use account details to check the
actual state.

## Email verification

New accounts provide an email address during website signup. The account
is created even if mail delivery fails, so the player can sign in and
request another link. Existing players can add or replace an email
address from account settings by entering their current website password.
Their website and game logins continue working before verification.

The database saves the pending address and a SHA-256 hash of a random
256-bit token for 24 hours. It never saves the original token. Only after
the write succeeds is the mail job queued. The link uses the HTTPS site
with the token in the URL fragment. The browser removes the fragment and
asks the player to confirm using a same-origin POST. Opening the email or
automatically following its link does not verify an address.

Redeeming the token promotes the pending address, removes the pending
token and leaves the game and website credentials unchanged. A resend
invalidates the previous link. A previously verified address remains
verified until a new address is confirmed. The same mailbox may be used
by more than one account; email is not a login name.

## Website password recovery

The recovery request accepts `username` (website username) and `email`.
It always returns the same acknowledgement, even if nothing matches.
Only a matching, verified address receives mail. The database stores a
separate SHA-256 hash of a random 256-bit reset token for 30 minutes.
A new reset request replaces the previous token. Confirming a changed
email address also cancels any outstanding reset link.

The reset email link uses the HTTPS site with the token in a fragment.
The page removes the fragment and asks the player to choose a new
website password. The POST takes `token` and `web_password`. It does
not require a website session and does not create one.

The database worker checks the token, expiry and new password. The new
password must be 10–256 characters and different from the old website
and game passwords. It stores the new Argon2id hash and consumes the
token in one transaction. Any pending email change is cancelled, and
existing website sessions for that account are revoked, even if the
browser disconnected before the database replied. If a database IPC
failure leaves the reset target unknown, all website sessions are
cleared as a precaution. Game logins and sessions are unchanged.

If a reset result is uncertain, try signing in with the new password
before requesting another link.

## Website sessions

Session tokens are 32 random bytes encoded as 64 hexadecimal characters.
The server stores only their SHA-256 hashes, together with the player ID
and session times. A token expires after 30 minutes of inactivity or 12
hours total. At most 1,024 sessions can exist at once. Expired sessions are
removed when checked or when a new session is created. Logout and server
shutdown invalidate sessions. Website login does not create a game login
or a character, and website logout does not disconnect the game.

## Character context

After signing in, the player can view the characters linked to their
account, including their alliance name and role. The private database
operation `private.account.web_characters` uses the player ID from the
website session. It does not accept a player ID from the browser.
The website can select a character for display without a game session.
This context is also used to edit character plugin settings.

## Create an alliance

The website uses `create_alliance($token, \%params, $callback)` with
`character_id` and `name`. The player ID comes from the session. The
worker first checks that the character belongs to the player. It checks
ownership and membership again in the existing `alliance.create`
transaction. The selected character must not already belong to an
alliance.

An owned character's live alliance delivery is paused during the write.
The server applies the confirmed membership to all of that character's
game connections, even if the website request times out or signs out.
An uncertain database result invalidates cached membership. No new
database tables are needed. Other management actions will use the same
ownership and server-side permission checks.

## Invitations

The website calls the existing worker methods for alliance status,
character lookup, invite, invitations, accept and decline. The
`alliance_status`, `alliance_find_character`, `alliance_invite`,
`alliance_invitations`, `alliance_accept` and `alliance_decline`
service methods all take the website token, a hash of fields containing
the selected character ID, and a callback. The player ID always comes
from the website session. The worker checks ownership, invitation
permission and the intended recipient. Characters may receive and
decline invitations while allied. They must leave before accepting.
Invitations survive leaving an alliance. Sending an invitation to a
member of the sender's own alliance is rejected. Accepting uses the same live
membership settlement as creating an alliance. No new tables or game
RPCs are needed.

## Roster and membership changes

The status operation includes a roster with character IDs, names and
roles. The website service methods `alliance_leave` and
`alliance_remove` use the existing game worker transactions. Leave
requires ownership of the selected character and regular membership.
Remove first reads the caller's alliance status and checks that the
caller is the administrator and the target is a different member.
Only the affected character's live membership is paused. The worker
rechecks membership and administrator rights and clears the departing
character's grants. Settlement updates live sessions even when the
website request times out or the user signs out.

## Member permissions

The `alliance_permission_grant` and `alliance_permission_revoke`
methods accept the website token, a hash with `character_id`,
`target_character_id` and `permission`, and a callback. The service
checks the caller's current administrator role, supported permission
and target membership, and the existing worker transactions recheck
these rules. The administrator's own rights are implicit. Status
returns the selected character's effective permissions; an administrator
also receives the individual permissions of roster members.
Standing and warranty changes use a settlement callback to invalidate
the target's cached access even if the HTTP caller times out or signs
out. No new database tables or game RPCs are needed.

## Transfer administration

The `alliance_transfer` method accepts the website session token,
`character_id`, `target_character_id` and a callback. Only the current
administrator may transfer to another member of the same alliance.
The worker checks authority again and updates the administrator and
permission grants in one transaction. The outgoing administrator
receives the default member grants; the incoming administrator receives
all rights implicitly. No other membership or alliance data changes.

Both characters' live membership is paused together until the worker
settles, even if the website session ends or the request times out.
An uncertain result invalidates both characters' cached membership.
The operation is not exposed on the game port.

## Asteroid contributions and disbanding

Only the current alliance administrator may contribute private scans.
The website can publish missing records immediately or offer them to a
different alliance by its exact name. The recipient's administrator
must accept the offer. Both administrators can see its status. The
recipient may decline and the sender may cancel a pending offer.

Acceptance copies the source's current private collection, skipping
rocks already present in the public or recipient collection. The source
keeps its records. A new offer receives a new ID; a stale acceptance
cannot accept a replacement offer. Transferring source administration
cancels pending outgoing offers.

Only the last member may disband. They must resolve pending offers first.
The administrator chooses to publish or discard the remaining private
scans. To donate privately before disbanding, send an offer and wait
until it is accepted, then disband. The disband operation is atomic and
pauses live membership using the same settlement path as regular leave.
Public data and previously accepted contributions are not deleted.
Standings, warranties, permissions, invitations and offer rows belonging
to the disbanded alliance are removed. The character and account remain.

## Skynet administration

A Skynet administrator is a website account, not a character or an
alliance role. All accounts default to ordinary players. Only the local
operator tool (`tools/skynet-admin`) can grant or revoke this privilege.
A website session still uses the normal website credentials and receives
its own privilege in account details. The game login does not return
the privilege and has no global administration methods.

The administrator account-list operation derives the caller's player ID
from the authenticated website session. The database tests the current
privilege in the same query that reads the account list. Never authorize
global administration using a browser-supplied role or a cached login
flag. The website's Administration view uses the flag to show or hide
its navigation item, but a fresh account-list request is required
before showing any records. The page clears old records on refresh,
navigation, sign-out or failure. A rejected administrator request
returns the player to the Account view; an expired session returns
to sign-in. The character list includes the separate permanent VO ID
where one has been linked. The administrator alone can link an unlinked
record using `admin_link_character`. The worker verifies the current
administrator role in the same transaction as the write. Duplicate
links to the same record are harmless, but a linked ID cannot be moved
or replaced by this operation. Public game login requires a permanent
VO ID. A matching legacy record must be linked by the administrator
before the player can use that record in the game. New characters have
their own Skynet records, even when a linked character has the same name.

The `admin_remove_character` method takes the website token, a hash with
`character_id`, and a callback. The administrator list retains
`retired_at` for previously retired records; the new operation removes
active or previously retired records. The current administrator role
is checked before pausing live membership changes and again inside the
worker transaction. The server closes only sessions selecting the
removed character on successful or uncertain settlement, even after an
HTTP timeout or logout. The player's account and account-wide settings
are untouched. Login with the same VO ID creates a fresh Skynet record.
The old Skynet ID cannot be reused by that or any other character.

## Plugin preferences

The `settings_get` and `settings_set` methods take the website
session token, a parameter hash, and a callback. Omit `character_id`
for account scope. The database worker checks that any supplied
character belongs to the authenticated account. Reads also work
before the player has linked a game character.

The website's Settings view uses these methods to read and save one
preference at a time. It shows account preferences even if the player
has no characters, and shows character preferences for the selected
character when available. It reads the server values after a save,
including an uncertain result. It hides unavailable settings instead of
showing made-up defaults.

The settings list supplies defaults for missing values. Saving requires
a supported name and boolean value in the correct scope. It changes one
preference without replacing the rest. The game port can read settings
but cannot write them. Connection details, credentials, and alliance
permissions cannot be stored as plugin preferences.

After a successful or uncertain write, settlement sends
`settings.invalidated` to the affected sessions, even after website
logout or timeout. Game clients request a fresh snapshot. No new
dependencies are required.

## Before deployment

The optional HTTP adapter and player account pages are implemented, but the
public HTTPS proxy is not configured yet. The adapter sets host-only Secure,
HttpOnly and SameSite cookies, requires same-origin JSON requests for
changes, caps request sizes, and limits account requests. Before public
access, configure and verify the trusted proxy, its connection timeouts
and logs.

Existing game-only development accounts are not automatically given
website ownership. A trusted provisioning step is still required.
Public game authentication requires a linked website account. Only the
game credentials are sent on the TCP connection; website credentials
remain on HTTPS.
