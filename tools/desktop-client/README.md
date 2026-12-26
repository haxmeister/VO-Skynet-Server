# Skynet desktop client

This development tool uses the same TCP and JSON protocol as the game client
will use. It can connect, disconnect, send a server or database ping, and display incoming and
outgoing JSON. It does not log in yet.

Install RmlUi 0.06 or later on your graphical desktop, in addition to the
server dependencies. Run these commands from the repository root:

```sh
perl bin/skynet-server
```

In another terminal:

```sh
perl tools/desktop-client/skynet-client
```

Select **Connect**, then **Ping**. The inspector should show
`system.ping` and `system.pong`. Select **Disconnect** to close the link.
Select **Database Ping** to test the worker process. The inspector should show
`system.database_ping` and `system.database_pong` with `ok: 1`.
Select **Read Counter** to read the stored value. Select **Increment Counter**
to add one, then read it again. Restart the server, reconnect, and read
the counter to check that it was saved. The worker creates the database
automatically.

The default server is localhost, port 6736. Use `--host` and `--port`
to change it. Do not use plain TCP for credentials or private data.

The network tests do not require RmlUi or a display:

```sh
prove -lvr tools/desktop-client/t
```
