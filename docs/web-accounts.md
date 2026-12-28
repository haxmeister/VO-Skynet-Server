# Website account backend

This is the private account service for the future Skynet website. It runs
in the Skynet main process. It does not open a network listener or an SQLite
connection. It uses the existing database worker.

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
| `details` | Session token, callback | Returns the session owner's player ID, web username and game username. |
| `change_game_credentials` | Session token, fields, callback | Requires the current website password and changes only game credentials. |
| `logout` | Session token | Ends that website session and returns `{ ok => 1 }`, even if already expired. |
| `clear_sessions` | None | Ends all website sessions when the server stops. |

Registration fields are `web_username`, `web_password`, `game_username`
and `game_password`. The usernames may match, but the passwords must be
different. New passwords must be 15 to 256 characters long. Usernames
contain 3 to 32 ASCII letters, digits or underscores. These rules do not
change the local-only development game RPC.

Login fields are `username` and `password`, for website credentials only.
A successful login includes a private top-level `session_token` in the
reply, separate from the safe `result` account fields. This is for the
future HTTP cookie adapter. Never send a token in the JSON response body,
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

## Website sessions

Session tokens are 32 random bytes encoded as 64 hexadecimal characters.
The server stores only their SHA-256 hashes, together with the player ID
and session times. A token expires after 30 minutes of inactivity or 12
hours total. At most 1,024 sessions can exist at once. Expired sessions are
removed when checked or when a new session is created. Logout and server
shutdown invalidate sessions. Website login does not create a game login
or a character, and website logout does not disconnect the game.

## Before deployment

The HTTP listener and web pages are not implemented yet. Do not expose
the backend to the public internet until the HTTP layer provides:

- HTTPS, with the account web listener restricted to a trusted local proxy.
- Host-only, Secure, HttpOnly, SameSite cookies. Rotate or remove the
  previous cookie and session on sign-in, reauthentication and sign-out.
- CSRF protections for state-changing requests, including login and signup.
- Request size limits and abuse controls for login, signup and credential
  changes.
- A check against common or compromised passwords before accepting new
  credentials.
- No passwords or tokens in application or proxy logs.

Existing game-only development accounts are not automatically given
website ownership. A trusted provisioning step is still required.
Remote game authentication is still disabled.
