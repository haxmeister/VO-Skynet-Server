# Skynet desktop client

This development tool uses the same TCP and JSON protocol as the game client
will use. It can connect, disconnect, send a server or database ping, and display incoming and
outgoing JSON. It can also register and log in to a development account
and choose from the characters already linked by game login.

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

## Test account login

1. Connect to the local server.
2. Enter a username and any nonempty disposable test password.
3. Click **Register** to create the account and log in automatically.
   For an existing account, click **Login** instead. The password field
   is cleared after each request; the inspector redacts it.
4. If you have no characters yet, simulate a game login in another terminal
   using `nc 127.0.0.1 6736` and the following JSON line with your own
   disposable account details:

   ```json
   {"action":"account.login","username":"TestPlayer","password":"test","character_name":"My Pilot"}
   ```

5. Click **Refresh**. Choose the character by name from the dropdown and
   click **Select**. The current account and character appear above the
   inspector. The list also loads automatically at desktop login.
6. Open another desktop client, log in using the same account, and select a
   character. Both connections remain independent. Try **Logout** on one.

There is no manual character creation in the desktop client. The actual
VO plugin is not implemented in this milestone.

## Test alliances

1. Select a character from your account.
2. Enter a name and click **Create Alliance**. Click **Status / Members** to
   inspect its members and your role.
3. In another desktop or simulated game client, register another account,
   attach a different character, and log in.
4. On the alliance administrator's desktop, enter the other character's name
   and click **Find**. Copy its Skynet ID from the inspector into
   **Character ID**, then click **Invite**.
5. On the invited character's desktop, click **Invitations**. Enter the
   invitation ID shown in the inspector and click **Accept** or **Decline**.
6. Use **Status / Members** to check membership on both connections.
   An administrator may use **Remove** with a member's ID. A regular
   member may use **Leave**.

The membership label updates after a successful operation on this client.
Use **Status / Members** to refresh changes made by another session.
Permission delegation and administrator transfer/disband are not implemented yet.

The character records are for development only; no VO character ownership
verification has been implemented. Account actions require a loopback
server. Do not use real or reused passwords.

The default server is localhost, port 6736. Use `--host` and `--port`
to change it. Do not use plain TCP for credentials or private data.

The network tests do not require RmlUi or a display:

```sh
prove -lvr tools/desktop-client/t
```
