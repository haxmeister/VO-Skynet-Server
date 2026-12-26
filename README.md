# Skynet Server

Skynet is a new Perl server for Vendetta Online, built on Linux::Event.
It will bring together Skynet's alliance features and Flyboy's asteroid data.

See [the architecture](docs/architecture.md) for our agreed design and
development plan.

## Requirements

- Linux
- Perl 5.36 or later
- Linux::Event 0.122 or later

## First milestone

The server currently accepts TCP connections, tracks them, and closes them
when they disconnect or the server stops. It discards incoming bytes. Login,
the JSON protocol, SQLite, and the desktop client are not implemented yet.

Run it from the repository root:

```sh
perl bin/skynet-server
```

The default address is `127.0.0.1:6736`, so only local clients can connect.
To select a different local port, run:

```sh
perl bin/skynet-server --port 6767
```

In another terminal, connect with a TCP client such as `nc` (if installed):

```sh
nc 127.0.0.1 6767
```

The server prints when the connection opens and closes; no application reply
is expected yet. Press Ctrl+C in the server terminal to stop it.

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
configuration, database, or GUI is needed.
