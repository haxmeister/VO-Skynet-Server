# Skynet desktop client

See the [Skynet client API](../../docs/api.md) for the complete RPC and event reference.

This development tool uses the same TCP and JSON protocol as the game client
uses: U32BE-framed JSON. Restart the updated server before connecting
with the updated desktop client. It can connect, disconnect, send a
server or database ping, and display incoming and outgoing JSON. It can also register and log in to a development account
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

The client has four tabs:
- **Server**: server and database tests, development counter, and the raw protocol log.
- **Account**: registration, login, logout, and selecting a character.
- **Alliance**: current membership, member list, invitations, and alliance management.
- **Chat**: public and alliance conversations, with separate live histories.

The server connection and current account/character stay visible in every tab.
The feedback line reports success or errors without having to read JSON.
The client remembers the protocol log when switching tabs.

Select **Connect**, then **Ping** in the **Server** tab. The inspector should show
`system.ping` and `system.pong`. Select **Disconnect** to close the link.
Select **Database Ping** to test the worker process. The inspector should show
`system.database_ping` and `system.database_pong` with `ok: 1`.
Select **Read Counter** to read the stored value. Select **Increment Counter**
to add one, then read it again. Restart the server, reconnect, and read
the counter to check that it was saved. The worker creates the database
automatically.

## Test account login

1. Connect to the local server and open the **Account** tab.
2. Enter a username and any nonempty disposable test password.
3. Click **Register** to create the account and log in automatically.
   For an existing account, click **Login** instead. The password field
   is cleared after each request; the inspector redacts it.
4. If you have no characters yet, open a game login simulator in another
   terminal (leave your desktop client connected):

   ```sh
   perl tools/desktop-client/skynet-client --simulate-game
   ```

5. In the simulator, click **Connect**, open **Account**, enter the same account credentials
   and a test name in **Current game character**, then click **Game Login**.
   The server attaches and selects that character automatically. You can
   exercise alliance functions directly from the simulator.
6. In your original desktop client, open **Account**, click **Refresh**, choose the character
   by name, then click **Select**. The game and desktop connections remain
   independent.
7. To make another test character, log out of the simulator, change the
   name in **Current game character**, reenter the test password, and
   click **Game Login** again.

The simulator is a local development tool, not a VO plugin. The Account tab
lists all linked characters, including in the simulator. The simulator marks
its active character but cannot switch it during game login. The normal
desktop client does not supply or create character names. It only chooses
from characters attached by game login. Registration in either mode logs
in without selecting a character; log out first before using **Game Login**
on a newly registered account.

## Test alliances

1. Select a character in **Account**, then open **Alliance**.
2. If the character has no alliance, enter an alliance name and click
   **Create**. The membership and member list are displayed directly.
3. In another desktop or simulated game client, register another account,
   attach a different character, and log in.
4. On the administrator's Alliance tab, enter the other character's exact name
   under **Invite a character** and click **Find**. Choose the matching
   character from the dropdown, then click **Invite**.
5. On the invited character's Alliance tab, click **Refresh invitations**.
   Select the invitation by alliance name and inviter, then click **Accept**
   or **Decline**.
6. Click **Refresh** under Membership to check changes on both connections.
   An administrator can select a member by name and click **Remove member**.
   A regular member can click **Leave alliance**.

The Alliance tab shows only controls relevant to the selected character's
current membership and role. You do not need to copy IDs from the protocol log.
Membership is refreshed when opening the tab; click **Refresh** again to see
changes from another session while the tab is open.
### Test invitation permission

1. Sign in as the alliance administrator and open **Alliance**.
2. Select a regular member from the member dropdown, choose the invitation permission, and click **Grant**.
   The member list marks that character as **Member (can invite)**.
3. In the member's session, open **Alliance** and click **Refresh** under
   Membership. The **Invite a character** section is now available.
4. Find and invite another unaffiliated character. The recipient still has
   to accept the invitation.
5. Back in the administrator's session, select the member and the invitation permission, then click
   **Revoke**. The member's next invitation will fail even before
   they refresh. Refresh the member's Alliance tab to hide the invite controls.

Only the administrator can grant or revoke permissions or remove members.
Leaving or being removed clears delegated permission. Previously sent
invitations remain valid after revocation.

The same controls grant or revoke asteroid reading and scan submission
permissions for alliance data. Regular members have both by default.
These controls manage permission only; this client cannot submit scans.
Administrator transfer/disband is not implemented yet.

## Test chat

Open two or more desktop clients or game simulators and log in with selected
characters. Open **Chat**, select **Public**, type a message below the chat
log, and press Enter or click **Send**. All connected characters, including
the sender, see it.

Select **Alliance** to send messages only to members of the active
character's alliance. Use **Refresh membership** if the alliance changed
in another session. Removing a character from an alliance stops private
delivery on all of its connections, even before they refresh the interface.

The client keeps up to 100 recent messages in memory and displays public
and alliance chat separately. It clears history when the selected identity
changes. Chat message text is redacted from the general protocol inspector;
read it in the Chat tab. No history is stored on the server.

The character records are for development only; no VO character ownership
verification has been implemented. Account actions require a loopback
server. Do not use real or reused passwords.

The default server is localhost, port 6736. Use `--host` and `--port`
to change it. Do not use plain TCP for credentials or private data.

The network and layout tests do not require RmlUi or a display. The native RmlUi regression test runs in headless mode if RmlUi is installed:

```sh
prove -lvr tools/desktop-client/t
```

## Test intelligence

Open **Intelligence** after selecting a character in an alliance.
The online roster shows only connected game sessions in that alliance
and their last recorded sectors. The page refreshes membership and
presence about every five seconds while open. The **Refresh** button
requests a new snapshot. Sightings appear live, newest first, and are
kept only in this client's current session (up to 100 reports).

An administrator can grant or revoke **View online characters**,
**Report sightings**, and **Receive sightings** independently in the
Alliance tab. Regular members have these grants by default.

For local testing, use a disposable database or a test alliance:

1. Start a second client with
   `perl tools/desktop-client/skynet-client --simulate-game`.
2. Log in using a linked character in the same alliance. In
   **Intelligence**, enter a sector such as Odia M-14 and click
   **Enter sector**. The desktop roster shows that game's character at
   the named location on the next refresh.
3. Enter a test character name in **Observed character** and click
   **Report sighting**. Authorized alliance clients receive the event.
4. Revoke the simulator's reporting or another member's receiving
   permission and try again. The server enforces the grant even before
   the recipient refreshes.
5. Log out of the simulator. Its game presence disappears on the next
   refresh, unless the same character has another active game session.

Ordinary desktop sessions cannot submit locations or sightings. The
simulation controls appear only with an explicit game login in
`--simulate-game` mode. Reports are test events, not verified VO sightings;
the server does not save them.

## Test character standings

In **Intelligence**, choose **Standings**. Members with reading permission
get the complete alliance list in small pages. Use **Search** to narrow
the displayed rows by character name; the search uses the local cache.
**Reload** fetches a new list. The first 100 matching rows are displayed.

An administrator or a member with **Edit standings** can enter a character
name (even one not registered with Skynet), choose Ally, Neutral or KOS,
optionally enter a note, and click **Save**. **Remove** deletes that name's
base standing without revoking any warranty. There is no simulated game
session requirement for editing. Characters with neither a standing nor
a warranty have no record.

Open a second client using a member of the same alliance and leave the
Standings subtab open. Edits appear without a manual refresh. Change the
member's **Read standings**, **Edit standings**, or **Edit warranties** grant in the Alliance tab
to test access changes. Use a different alliance to verify that lists are
independent. Standings survive server restarts.

## Test warranties

Use the **Warranty protection** section of **Intelligence → Standings**.
It is visible to an administrator or a character granted **Edit warranties**.
Enter any character name and a duration, such as `24d`, `2h`, `30m` or
`60s`; bare numbers mean seconds. Click **Grant / extend** to start or
extend the warranty. **Revoke warranty** removes protection without
changing the base standing.

To test expiration quickly, grant KOS to a test character, then grant a
short warranty, such as `10s`. The list displays PROTECTED, the live
remaining time and the base KOS standing. When the time reaches zero,
the row displays KOS and Warranty expired without a request to the server.
Renew it before expiration to see the extra time added. If you remove
its base standing while protected, the protection remains active. An
expired warranty-only target displays UNKNOWN and Warranty expired.

A second authorized reader receives changes in real time. Revoke the
member's warranty editing grant to ensure they can no longer grant or
revoke protection. Skynet does not take in-game payments; these controls
test the warranty records only. The clock is estimated from the server's
timestamp and local monotonic time.

## Asteroids

Connect to Skynet and open the Asteroids tab. You do not need an account
to see public records. Select **Public + my alliance** to also view your
selected character's alliance data, if permitted. The result label shows
whether alliance data was included.
Enter a system such as Odia to search all 256 sectors, or enter a specific
sector such as Odia M-14. Choose an ore to filter the results further.
Numeric sector IDs also work. Results display the system name and grid
coordinates, including the Unknown system when its ID is known. Leave
the minimum percentage empty to use 0, or enter a value from 0 to 100
when filtering by ore. Choose **Asteroids**, **Systems**, or **Sectors**
in the Show selector and click Search. Systems and sectors summarize all
matches in each location, with the match count and the best percentage
when filtering by ore. To narrow a system summary, enter that system and
choose Sectors, then enter a sector and choose Asteroids.

Use Previous and Next to move between pages of up to 50 results.
Individual asteroid rows list the recorded ore percentages;
a missing ore is not treated as zero. All public records are searched
without regard to their source.

Click **Ore summary (all ores)** to see counts and ore percentages
across the location without paging. Enter a sector or system, or leave
the location empty to summarize the whole universe. The summary ignores
the selected ore, minimum and grouping controls. Each ore row shows
its asteroid count, best, average and minimum percentages.

The server administrator must first [load the staging database](../flyboy-import/README.md)
into Skynet. There is intentionally no manual scan submission form, even
when simulating a game login. Scan submissions are tested against
disposable databases and will come from the future VO plugin.
