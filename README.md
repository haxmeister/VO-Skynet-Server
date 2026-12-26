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
- DBI and DBD::SQLite (used only by the worker)

Install the server dependencies with `cpanm Linux::Event DBI DBD::SQLite`
if they are not already installed.

## Current milestone

The server currently accepts TCP connections, tracks them, and closes them
when they disconnect or the server stops. Native newline framing carries UTF-8
JSON messages. The categorized RPC router supports `system.ping`. The
standalone database worker accepts asynchronous requests over private pipes.
It owns all SQLite reads and writes. A development counter tests persistent
storage. Login, alliances, and asteroid import are not implemented yet.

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
database. Keep custom database paths and their WAL files out of Git.

To exercise the worker by itself:

```sh
printf '%s\n' '{"id":1,"operation":"system.ping","params":{}}' | perl bin/skynet-db-worker --database skynet.sqlite3
```

For a graphical test tool, see the [desktop client](tools/desktop-client/README.md).

Do not expose this development listener to the public internet.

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
