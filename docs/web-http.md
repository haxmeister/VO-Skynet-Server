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
| POST | /api/account/register | web_username, web_password, game_username, game_password |
| POST | /api/account/login | username, password (website credentials) |
| GET | /api/account | None |
| POST | /api/account/game-credentials | web_password, game_username, game_password |
| POST | /api/account/logout | Empty object |

Replies contain `ok` and either `result` or `error` (logout only needs
`ok`). Signup returns HTTP 201 on success and does not log in.
Login and game credential changes place a website session token only in
the Set-Cookie header; it is never in the JSON body. The
`__Host-skynet_session` cookie is Secure, HttpOnly, SameSite=Strict and
has Path=/ with no Domain. Logging out removes the session and expires
the cookie. Each successful credential change replaces the website cookie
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
| Signup, login and credential changes combined | 40/minute overall |
| Login | 10/minute per IP, 8/minute per website username (case-insensitive) |
| Signup | 3 per 10 minutes per IP |
| Credential changes | 5/minute per IP and 5/minute per website session |

IPv6 limits use the /64 prefix. The rate table is bounded to 4,096 keys
and fails closed when full. Limits reset when the server restarts. These
are small-community development defaults; tune them after load tests.

## Remaining work

Build the website pages and configure real HTTPS on the VPS. Check new
passwords against a common or compromised password list before enabling
public registration or changes. Test the proxy's header replacement and
timeouts as well as cookie behavior in a browser. Remote game login
remains disabled.
