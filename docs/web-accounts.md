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
by more than one account; email is not a login name. Recovery will be a
separate feature.

## Website sessions

Session tokens are 32 random bytes encoded as 64 hexadecimal characters.
The server stores only their SHA-256 hashes, together with the player ID
and session times. A token expires after 30 minutes of inactivity or 12
hours total. At most 1,024 sessions can exist at once. Expired sessions are
removed when checked or when a new session is created. Logout and server
shutdown invalidate sessions. Website login does not create a game login
or a character, and website logout does not disconnect the game.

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
