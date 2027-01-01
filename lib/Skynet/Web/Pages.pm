package Skynet::Web::Pages;

use v5.36;

# Static, installed with the Perl modules. No template input, filesystem
# paths derived from requests, external scripts, fonts or other resources.
my $html = <<'HTML';
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta name="color-scheme" content="dark">
  <title>Skynet | Player account</title>
  <link rel="stylesheet" href="/assets/account.css">
  <script src="/assets/account.js" defer></script>
</head>
<body>
  <header class="topbar">
    <div class="brand"><span class="mark" aria-hidden="true"></span> SKYNET</div>
    <span class="subtitle">Player account</span>
  </header>
  <main>
    <div id="notice" role="status" aria-live="polite" hidden></div>
    <noscript><p class="notice">JavaScript is required to manage your Skynet account. No credentials can be submitted without it.</p></noscript>
    <section id="loading" class="panel" aria-labelledby="loading-title" hidden>
      <h1 id="loading-title" tabindex="-1">Connecting to Skynet</h1>
      <p>Checking your website session.</p>
      <button id="retry" type="button" hidden>Try again</button>
    </section>
    <section id="login" class="panel" aria-labelledby="login-title" hidden>
      <h1 id="login-title" tabindex="-1">Sign in</h1>
      <p>Use your website login to manage your Skynet account.</p>
      <form id="login-form" method="post" action="/api/account/login">
        <label>Website username<input name="username" autocomplete="username" autocapitalize="none" spellcheck="false" required pattern="[A-Za-z0-9_]{3,32}" maxlength="32"></label>
        <label>Website password<input type="password" name="password" autocomplete="current-password" required maxlength="256"></label>
        <button type="submit">Sign in</button>
      </form>
      <button type="button" class="link refresh" id="show-forgot">Forgot password?</button>
      <div class="switch">New to Skynet? <button type="button" class="link" id="show-register">Create an account</button></div>
    </section>
    <section id="register" class="panel wide" aria-labelledby="register-title" hidden>
      <h1 id="register-title" tabindex="-1">Create an account</h1>
      <p>Choose two separate logins for one Skynet account. Usernames must have 3–32 letters, numbers or underscores. New passwords must have 10–256 characters.</p>
      <form id="register-form" method="post" action="/api/account/register">
        <div class="credentials">
          <fieldset>
            <legend>Website login</legend>
            <p>Use this only on the secure account website. Never enter it in the game. Verify your email address so you can recover this password if needed.</p>
            <label>Email address<input name="email" type="email" autocomplete="email" required maxlength="254"></label>
            <label>Website username<input name="web_username" autocomplete="username" autocapitalize="none" spellcheck="false" required pattern="[A-Za-z0-9_]{3,32}" maxlength="32"></label>
            <label>Website password<input name="web_password" type="password" autocomplete="new-password" required minlength="10" maxlength="256"></label>
            <label>Confirm website password<input name="confirm_password" type="password" autocomplete="new-password" required minlength="10" maxlength="256"></label>
          </fieldset>
          <fieldset>
            <legend>Game login</legend>
            <p>Use this login in the Skynet game plugin. It must have a different password.</p>
            <label>Game username<input name="game_username" autocomplete="off" autocapitalize="none" spellcheck="false" required pattern="[A-Za-z0-9_]{3,32}" maxlength="32"></label>
            <label>Game password<input name="game_password" type="password" autocomplete="new-password" required minlength="10" maxlength="256"></label>
          </fieldset>
        </div>
        <p class="warning">Do not reuse your Vendetta Online password or a password from another service. The game connection is not encrypted.</p>
        <button type="submit">Create account</button>
      </form>
      <div class="switch">Already registered? <button type="button" class="link" id="show-login">Sign in</button></div>
    </section>
    <nav id="console-nav" aria-label="Skynet management" hidden>
      <div class="console-links">
        <button type="button" class="secondary" id="nav-account" aria-controls="account">Account</button>
        <button type="button" class="secondary" id="nav-characters" aria-controls="characters">Characters</button>
        <button type="button" class="secondary" id="nav-alliance" aria-controls="alliance">Alliance</button>
        <button type="button" class="secondary" id="nav-settings" aria-controls="settings">Settings</button>
        <button type="button" class="secondary" id="nav-administration" aria-controls="administration" hidden>Administration</button>
      </div>
      <label class="context-select" id="character-context">Character
        <select id="character-select" disabled></select>
      </label>
      <button type="button" id="logout" class="secondary">Sign out</button>
    </nav>
    <section id="account" class="panel wide" aria-labelledby="account-title" hidden>
      <h1 id="account-title" tabindex="-1">Your account</h1>
      <dl class="details">
        <div><dt>Website username</dt><dd id="web-name"></dd></div>
        <div><dt>Game username</dt><dd id="game-name"></dd></div>
        <div><dt>Player ID</dt><dd id="player-id"></dd></div>
      </dl>
      <div class="section-heading">
        <h2>Email address</h2>
        <p id="email-status"></p>
        <p id="pending-email" hidden></p>
        <form id="email-form" method="post" action="/api/account/email">
          <label>Email address<input name="email" type="email" autocomplete="email" required maxlength="254"></label>
          <label>Current website password<input name="web_password" type="password" autocomplete="current-password" required maxlength="256"></label>
          <button type="submit">Send verification link</button>
        </form>
      </div>
      <div class="section-heading">
        <h2>Change game credentials</h2>
        <p>Your website login and player ID will stay the same. Changing your game login signs out all existing game and desktop sessions for this account.</p>
      </div>
      <form id="change-form" method="post" action="/api/account/game-credentials">
        <label>Current website password<input name="web_password" type="password" autocomplete="current-password" required maxlength="256"></label>
        <label>Game username<input name="game_username" autocomplete="off" autocapitalize="none" spellcheck="false" required pattern="[A-Za-z0-9_]{3,32}" maxlength="32"></label>
        <label>New game password<input name="game_password" type="password" autocomplete="new-password" required minlength="10" maxlength="256"></label>
        <p class="warning">Use a different password from your website or Vendetta Online login.</p>
        <button type="submit">Save game credentials</button>
      </form>
      <button type="button" class="link refresh" id="refresh">Refresh account details</button>
    </section>
    <section id="characters" class="panel wide" aria-labelledby="characters-title" hidden>
      <h1 id="characters-title" tabindex="-1">Your characters</h1>
      <p id="character-status" role="status"></p>
      <ul id="character-list" class="character-list" aria-label="All linked characters" hidden></ul>
      <dl class="details" id="character-info" hidden>
        <div><dt>Character</dt><dd id="character-name"></dd></div>
        <div><dt>Alliance</dt><dd id="character-alliance"></dd></div>
        <div><dt>Alliance role</dt><dd id="character-role"></dd></div>
      </dl>
      <button type="button" class="link refresh" id="refresh-characters">Refresh characters</button>
    </section>
    <section id="alliance" class="panel wide" aria-labelledby="alliance-title" hidden>
      <h1 id="alliance-title" tabindex="-1">Alliance</h1>
      <p id="alliance-status" role="status"></p>
      <dl class="details" id="alliance-info" hidden>
        <div><dt>Character</dt><dd id="alliance-character"></dd></div>
        <div><dt>Alliance</dt><dd id="alliance-name"></dd></div>
        <div><dt>Role</dt><dd id="alliance-role"></dd></div>
      </dl>
      <form id="alliance-create-form" method="post" action="/api/alliance/create" hidden>
        <label>Alliance name<input name="name" required maxlength="64" autocomplete="off"></label>
        <p>Creating an alliance makes the selected character its administrator.</p>
        <button type="submit">Create alliance</button>
      </form>
      <section id="alliance-roster" class="section-heading" hidden>
        <h2>Members</h2>
        <div id="alliance-member-list" class="alliance-list"></div>
        <section id="alliance-permission-editor" class="section-heading" hidden>
          <div class="permission-heading">
            <h2 id="alliance-permission-title">Member permissions</h2>
            <button type="button" id="alliance-permission-close" class="secondary">Done</button>
          </div>
          <p>Changes take effect immediately.</p>
          <fieldset id="alliance-permission-list">
            <legend>Permissions</legend>
          </fieldset>
        </section>
        <section id="alliance-own-permissions" class="section-heading" hidden>
          <h2>Your permissions</h2>
          <ul id="alliance-own-permission-list"></ul>
        </section>
        <div id="alliance-leave-controls" hidden>
          <button type="button" id="alliance-leave" class="danger">Leave alliance</button>
        </div>
        <p id="alliance-admin-notice" hidden>Transfer administration to another member before leaving.</p>
      </section>
      <section id="alliance-contributions" class="section-heading" hidden>
        <h2>Asteroid contributions</h2>
        <p>Share missing asteroid discoveries without changing either collection's existing scans. Offers copy the current private collection when accepted.</p>
        <button type="button" id="alliance-contribute-public" class="secondary">Contribute to public collection</button>
        <form id="alliance-contribution-form" method="post" action="/api/alliance/contribution-offer">
          <label>Receiving alliance name<input name="name" required maxlength="64" autocomplete="off"></label>
          <button type="submit">Offer asteroid data</button>
        </form>
        <p id="alliance-contribution-status" role="status"></p>
        <div id="alliance-contribution-list" class="alliance-list"></div>
      </section>
      <section id="alliance-disband-controls" class="section-heading" hidden>
        <h2>Disband alliance</h2>
        <p>You are the only member. Disbanding removes the alliance, its private scans, standings, warranties and invitations permanently. Public data and previously accepted contributions remain.</p>
        <p>To contribute privately to another alliance, send an offer above and wait for acceptance before disbanding. Resolve pending offers first.</p>
        <button type="button" id="alliance-disband-public" class="danger">Disband and publish scans</button>
        <button type="button" id="alliance-disband-discard" class="danger">Disband and discard private scans</button>
      </section>
      <section id="alliance-invitations" class="section-heading" hidden>
        <h2>Invitations</h2>
        <p id="invitation-status" role="status"></p>
        <div id="invitation-list" class="alliance-list"></div>
      </section>
      <section id="alliance-invite-section" class="section-heading" hidden>
        <h2>Invite a character</h2>
        <form id="alliance-find-form" method="post" action="/api/alliance/find-character">
          <label>Exact character name<input name="name" required autocomplete="off"></label>
          <button type="submit">Find character</button>
        </form>
        <p id="alliance-find-status" role="status"></p>
        <div id="alliance-find-results" class="alliance-list"></div>
      </section>
      <p id="alliance-extra-status" role="status" hidden></p>
      <button type="button" class="link refresh" id="refresh-alliance">Refresh alliance</button>
    </section>
    <section id="settings" class="panel wide" aria-labelledby="settings-title" hidden>
      <h1 id="settings-title" tabindex="-1">Plugin settings</h1>
      <p>Changes are saved immediately and sync to connected Skynet game plugins. The chat and target-standing displays that use these preferences are still in development.</p>
      <fieldset id="settings-account" class="settings-group" disabled hidden>
        <legend>Account settings</legend>
        <p>Apply to all of your characters.</p>
        <label class="setting-option"><input id="setting-show_public_chat" type="checkbox">Show public chat</label>
        <label class="setting-option"><input id="setting-show_alliance_chat" type="checkbox">Show alliance chat</label>
      </fieldset>
      <fieldset id="settings-character" class="settings-group" disabled hidden>
        <legend id="settings-character-title">Character settings</legend>
        <p>Apply only to this character.</p>
        <label class="setting-option"><input id="setting-show_target_standing" type="checkbox">Show target standings</label>
      </fieldset>
      <p id="settings-status" class="settings-status" role="status" hidden></p>
      <button type="button" class="link refresh" id="refresh-settings">Refresh settings</button>
    </section>
    <section id="administration" class="panel wide" aria-labelledby="administration-title" hidden>
      <h1 id="administration-title" tabindex="-1">Skynet administration</h1>
      <p id="admin-status" role="status" hidden></p>
      <div class="admin-table-wrap" id="admin-account-list" role="region" aria-label="Registered accounts" tabindex="0" hidden>
        <table class="admin-table">
          <thead><tr><th scope="col">Player ID</th><th scope="col">Website username</th><th scope="col">Game username</th><th scope="col">Skynet role</th></tr></thead>
          <tbody id="admin-accounts"></tbody>
        </table>
      </div>
      <section class="section-heading" id="admin-character-section" hidden>
        <h2>Characters</h2>
        <p>Link a legacy character only when you know its original, permanent VO character ID. Linking does not change its Skynet owner or alliance. Game login uses permanent VO IDs. Ask the player to use /skynet account character to see their current ID. Remove a character to delete its Skynet record and settings. If that VO character logs in again, Skynet creates a new record. Previously retired characters can also be removed.</p>
        <p id="admin-character-status" role="status"></p>
        <div class="admin-table-wrap" id="admin-character-list" role="region" aria-label="Registered characters" tabindex="0" hidden>
          <table class="admin-table">
            <thead><tr><th scope="col">Character (Skynet ID)</th><th scope="col">Account (Player ID)</th><th scope="col">VO character ID</th><th scope="col">Status</th><th scope="col">Action</th></tr></thead>
            <tbody id="admin-characters"></tbody>
          </table>
        </div>
      </section>
      <button type="button" class="link refresh" id="refresh-administration">Refresh accounts</button>
    </section>
    <section id="verify" class="panel" aria-labelledby="verify-title" hidden>
      <h1 id="verify-title" tabindex="-1">Verify your email</h1>
      <p>Confirm this email address for the Skynet account that requested the link. If you did not request it, do not continue.</p>
      <button type="button" id="verify-confirm">Verify email</button>
      <button type="button" class="link" id="verify-cancel">Return to account</button>
    </section>
    <section id="forgot" class="panel" aria-labelledby="forgot-title" hidden>
      <h1 id="forgot-title" tabindex="-1">Forgot password?</h1>
      <p>Enter your website username and verified email address.</p>
      <form id="forgot-form" method="post" action="/api/account/password/request">
        <label>Website username<input name="username" autocomplete="username" autocapitalize="none" spellcheck="false" required pattern="[A-Za-z0-9_]{3,32}" maxlength="32"></label>
        <label>Verified email address<input name="email" type="email" autocomplete="email" required maxlength="254"></label>
        <button type="submit">Send reset link</button>
      </form>
      <div class="switch"><button type="button" class="link" id="forgot-cancel">Return to sign in</button></div>
    </section>
    <section id="reset" class="panel" aria-labelledby="reset-title" hidden>
      <h1 id="reset-title" tabindex="-1">Reset website password</h1>
      <p>Choose a new website password of 10–256 characters. Your game login will not change.</p>
      <form id="reset-form" method="post" action="/api/account/password/reset">
        <label>New website password<input name="web_password" type="password" autocomplete="new-password" required minlength="10" maxlength="256"></label>
        <label>Confirm website password<input name="confirm_password" type="password" autocomplete="new-password" required minlength="10" maxlength="256"></label>
        <p class="warning">Use a different password from your game or Vendetta Online login.</p>
        <button type="submit">Save new password</button>
      </form>
      <div class="switch"><button type="button" class="link" id="reset-cancel">Return to sign in</button></div>
    </section>
  </main>
  <footer>Skynet for Vendetta Online</footer>
</body>
</html>
HTML

my $css = <<'CSS';
:root {
  color-scheme: dark;
  font-family: system-ui, -apple-system, sans-serif;
  background: #101820;
  color: #e5edf2;
  font-size: 16px;
  --accent: #ffb455;
  --muted: #a8b7c3;
  --line: #324552;
}
* { box-sizing: border-box; }
[hidden] { display: none !important; }
body { margin: 0; min-height: 100vh; }
.topbar { display: flex; align-items: center; gap: 1.25rem; padding: 1.1rem max(1.25rem, calc((100% - 62rem)/2)); border-bottom: 1px solid var(--line); background: #14212a; }
.brand { display: flex; gap: .75rem; align-items: center; color: var(--accent); font-size: 1.1rem; font-weight: 750; letter-spacing: .16em; }
.mark { width: 1.25rem; height: 1.25rem; border: 2px solid var(--accent); transform: rotate(45deg); position: relative; }
.mark::after { content: ''; position: absolute; inset: 4px; background: var(--accent); }
.subtitle { color: var(--muted); font-size: .9rem; border-left: 1px solid var(--line); padding-left: 1.25rem; }
main { max-width: 58rem; margin: clamp(1.5rem, 6vw, 4.5rem) auto; padding: 0 1rem; }
.panel { max-width: 29rem; margin: 0 auto; padding: clamp(1.25rem, 4vw, 2rem); border: 1px solid var(--line); border-top: 3px solid var(--accent); border-radius: .5rem; background: #18252e; }
.panel.wide { max-width: 56rem; }
h1, h2 { margin: 0 0 .7rem; font-weight: 650; line-height: 1.2; }
h1 { font-size: clamp(1.6rem, 4vw, 2rem); }
h2 { font-size: 1.25rem; }
p { line-height: 1.5; color: var(--muted); margin: 0 0 1.25rem; }
form { display: grid; gap: 1.1rem; }
label { display: grid; gap: .45rem; font-size: .9rem; font-weight: 550; }
input, select { width: 100%; min-width: 0; font: inherit; color: #f1f6f8; padding: .75rem; border: 1px solid #536673; border-radius: .3rem; background: #101820; }
input:focus, select:focus, button:focus-visible, h1:focus-visible { outline: 2px solid var(--accent); outline-offset: 3px; }
button { font: inherit; font-weight: 650; cursor: pointer; padding: .75rem 1rem; color: #14212a; background: var(--accent); border: 1px solid var(--accent); border-radius: .3rem; }
button:hover:not(:disabled) { background: #ffd08b; }
button:disabled { opacity: .65; cursor: wait; }
button.link { width: auto; padding: .2rem 0; border: 0; color: var(--accent); background: transparent; text-decoration: underline; text-underline-offset: .2em; font-weight: 550; }
button.link:hover:not(:disabled) { color: #ffd08b; background: transparent; }
button.secondary { background: transparent; color: var(--accent); }
button.secondary:hover:not(:disabled) { background: #293a43; }
.switch { border-top: 1px solid var(--line); margin-top: 1.5rem; padding-top: 1rem; color: var(--muted); font-size: .9rem; }
.credentials { display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 1rem; }
fieldset { display: grid; align-content: start; gap: 1rem; margin: 0; padding: 1rem; border: 1px solid var(--line); border-radius: .3rem; min-width: 0; }
legend { color: var(--accent); font-weight: 650; padding: 0 .4rem; }
fieldset p { margin: 0; font-size: .87rem; }
.warning { color: #f6ce92; font-size: .85rem; margin: 0; }
#console-nav { display: flex; flex-wrap: wrap; align-items: end; gap: .75rem; max-width: 56rem; margin: 0 auto 1rem; padding: .85rem; border: 1px solid var(--line); border-radius: .5rem; background: #14212a; }
.console-links { display: flex; gap: .4rem; flex-wrap: wrap; }
.console-links button[aria-current="page"] { background: var(--accent); color: #14212a; }
.context-select { flex: 1 1 12rem; min-width: 0; max-width: 24rem; margin-left: auto; }
#console-nav select:disabled { opacity: .65; }
#character-status { margin: 1rem 0; }
#character-info { margin-bottom: 1rem; }
.character-list { display: grid; gap: .55rem; list-style: none; padding: 0; margin: .75rem 0 1rem; }
.character-row { display: flex; align-items: center; justify-content: space-between; gap: .75rem; flex-wrap: wrap; padding: .85rem 1rem; background: #101820; border: 1px solid var(--line); border-radius: .3rem; }
.character-row[data-selected="true"] { border-color: var(--accent); }
.character-row .character-label { min-width: 0; overflow-wrap: anywhere; }
.character-row .character-name { font-weight: 650; }
.character-row .character-faction { color: var(--muted); font-size: .8rem; margin-top: .2rem; }
.character-row .character-selected { color: var(--accent); font-size: .85rem; }
.character-row button { padding: .45rem .75rem; }
.details { display: grid; grid-template-columns: repeat(3, minmax(0, 1fr)); gap: 1px; border: 1px solid var(--line); border-radius: .3rem; background: var(--line); overflow: hidden; margin: 1.25rem 0 2rem; }
.details div { background: #101820; padding: 1rem; overflow-wrap: anywhere; }
dt { font-size: .78rem; color: var(--muted); margin-bottom: .35rem; }
dd { margin: 0; font-weight: 650; }
.section-heading { padding-top: 1rem; border-top: 1px solid var(--line); }
#change-form, #email-form, #alliance-create-form, #alliance-find-form { max-width: 32rem; }
#alliance-roster, #alliance-invitations, #alliance-invite-section { margin-top: 1.5rem; }
#alliance-leave-controls, #alliance-admin-notice { margin-top: 1rem; }
button.danger { background: transparent; border-color: #e58482; color: #ffaaa7; }
button.danger:hover:not(:disabled) { background: #472c30; }
#alliance-permission-editor, #alliance-own-permissions { margin-top: 1.5rem; }
.permission-heading { display: flex; align-items: center; justify-content: space-between; gap: 1rem; }
#alliance-permission-list { display: grid; grid-template-columns: repeat(auto-fit, minmax(min(100%, 17rem), 1fr)); gap: .75rem; }
.permission-option, .setting-option { display: flex; align-items: center; gap: .65rem; padding: .5rem; color: #e5edf2; }
.permission-option input, .setting-option input { width: 1.25rem; height: 1.25rem; flex: 0 0 auto; accent-color: var(--accent); }
.settings-group { max-width: 38rem; margin: 1.25rem 0; gap: .55rem; }
.settings-group legend { overflow-wrap: anywhere; max-width: 100%; }
.settings-group p { padding: 0 .5rem; }
.settings-status { margin: 1rem 0 0; }
.admin-table-wrap { max-width: 100%; overflow-x: auto; border: 1px solid var(--line); border-radius: .3rem; background: #101820; }
.admin-table-wrap:focus-visible { outline: 2px solid var(--accent); outline-offset: 3px; }
.admin-table { width: 100%; min-width: 28rem; border-collapse: collapse; text-align: left; }
.admin-table th, .admin-table td { padding: .85rem 1rem; border-bottom: 1px solid var(--line); overflow-wrap: anywhere; }
.admin-table th { color: var(--muted); font-size: .85rem; background: #14212a; }
.admin-table tbody tr:last-child td { border-bottom: 0; }
.admin-table .admin-role { color: var(--accent); font-weight: 650; }
#admin-status { margin: 1rem 0; }
#admin-character-section { margin-top: 1.5rem; }
.admin-link-form { display: flex; flex-wrap: wrap; gap: .5rem; min-width: 10rem; }
.admin-link-form input { flex: 1 1 9rem; width: auto; padding: .5rem; }
.admin-link-form button, .admin-character-action { padding: .5rem .8rem; }
.admin-table .retired-status { color: var(--muted); }
#alliance-own-permission-list { padding-left: 1.3rem; line-height: 1.65; color: #e5edf2; }
.alliance-list { display: grid; gap: .55rem; margin-top: .75rem; }
.alliance-row { display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: .7rem; padding: .85rem; border: 1px solid var(--line); border-radius: .3rem; background: #101820; }
.alliance-row > span { min-width: 0; flex: 1 1 12rem; overflow-wrap: anywhere; }
.alliance-row button { padding: .5rem .85rem; }
/* Use VO's live player-nation palette; never accept a color from a client. */
.faction-itani { color: #6080FF; }
.faction-serco { color: #FF2020; }
.faction-uit { color: #C0C000; }
#alliance-find-status, #alliance-extra-status { margin-top: 1rem; }
#email-form { margin-bottom: 2rem; }
#email-status, #pending-email { overflow-wrap: anywhere; }
.refresh { margin-top: 1.25rem; }
#notice, .notice { max-width: 56rem; margin: 0 auto 1rem; padding: .9rem 1rem; border: 1px solid #536673; border-left: 3px solid #7fd3ab; background: #18252e; border-radius: .3rem; overflow-wrap: anywhere; }
#notice[data-kind="error"] { border-left-color: #ff8c85; color: #ffd2cf; }
footer { color: var(--muted); font-size: .8rem; text-align: center; padding: 1rem; }
@media (max-width: 650px) { .credentials, .details { grid-template-columns: 1fr; } .topbar { gap: .8rem; } .subtitle { padding-left: .8rem; } .context-select { order: 1; flex-basis: 100%; max-width: none; } #console-nav #logout { margin-left: auto; } }
CSS

my $js = <<'JS';
'use strict';

const byId = id => document.getElementById(id);
const consoleViews = ['account', 'characters', 'alliance', 'settings', 'administration'];
const panels = ['loading', 'login', 'register', ...consoleViews, 'verify', 'forgot', 'reset'];
const forms = ['login-form', 'register-form', 'change-form', 'email-form', 'forgot-form', 'reset-form', 'alliance-create-form', 'alliance-find-form'].map(byId);
const notice = byId('notice');
let busy = false;
let verificationToken;
let resetToken;
let currentPlayer;
let hasAdminAccess = false;
let characterContexts = [];
let selectedCharacter;
let permissionEditor;
let loadedSettings;
const settingFields = {
  show_public_chat: { scope: 'account', label: 'Public chat' },
  show_alliance_chat: { scope: 'account', label: 'Alliance chat' },
  show_target_standing: { scope: 'character', label: 'Target standings' }
};
const permissionLabels = {
  invite: 'Invite other characters',
  asteroid_read: 'View alliance asteroid data',
  asteroid_write: 'Submit alliance asteroid scans',
  presence_read: 'View alliance presence and locations',
  sighting_report: 'Report player sightings',
  sighting_receive: 'Receive player sightings',
  standing_read: 'View player standings and warranties',
  standing_write: 'Edit player standings',
  warranty_write: 'Manage warranties'
};
function permissionLabel(permission) {
  return Object.hasOwn(permissionLabels, permission) ? permissionLabels[permission] : permission;
}
let characterListUnavailable = false;

function message(text = '', kind = 'info') {
  notice.textContent = text;
  notice.dataset.kind = kind;
  notice.hidden = !text;
}

function clearPasswords() {
  for (const field of document.querySelectorAll('input[type="password"]')) field.value = '';
}

function show(panel) {
  clearPasswords();
  if (!consoleViews.includes(panel)) setAdminAccess(false);
  if (panel === 'administration' && !hasAdminAccess) panel = 'account';
  for (const id of panels) byId(id).hidden = id !== panel;
  const inConsole = consoleViews.includes(panel);
  byId('console-nav').hidden = !inConsole;
  byId('character-context').hidden = panel === 'administration';
  for (const view of consoleViews) {
    if (view === panel) byId('nav-' + view).setAttribute('aria-current', 'page');
    else byId('nav-' + view).removeAttribute('aria-current');
  }
  if (panel !== 'settings') clearSettings();
  if (panel !== 'administration') clearAdministration();
  if (!inConsole) {
    currentPlayer = undefined;
    selectedCharacter = undefined;
    permissionEditor = undefined;
    setCharacters([]);
    for (const id of ['web-name', 'game-name', 'player-id', 'email-status', 'pending-email']) byId(id).textContent = '';
    byId('change-form').reset();
    byId('email-form').reset();
    byId('alliance-create-form').reset();
    byId('pending-email').hidden = true;
  }
  byId(panel + '-title').focus();
}

function setBusy(value) {
  busy = value;
  for (const control of document.querySelectorAll('button, input, select')) control.disabled = value;
  byId('character-select').disabled = value || characterContexts.length === 0;
}

// Only use fixed, same-origin API paths. The session remains an HttpOnly
// cookie; we do not save account data, passwords or tokens in web storage.
async function api(path, fields) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 15000);
  try {
    const headers = { Accept: 'application/json' };
    const options = {
      credentials: 'same-origin', cache: 'no-store', mode: 'same-origin',
      redirect: 'error', signal: controller.signal, headers
    };
    if (fields !== undefined) {
      options.method = 'POST';
      headers['Content-Type'] = 'application/json';
      headers['X-Skynet-CSRF'] = '1';
      options.body = JSON.stringify(fields);
    }
    const response = await fetch(path, options);
    const data = await response.json();
    if (!response.ok || !data.ok) {
      const error = new Error('Account request failed');
      error.status = response.status;
      error.detail = data.error;
      throw error;
    }
    return data.result;
  } finally {
    clearTimeout(timer);
  }
}

function errorText(error, action) {
  if (error.status === 429) return 'Too many requests. Wait a little and try again.';
  if (error.status === 401 && action === 'login') return 'Website username or password is incorrect.';
  if (error.status === 403) return action === 'change' || action === 'email'
    ? 'Website authentication failed. Check your current website password.'
    : 'The request was not authorized. Reload the page and try again.';
  if (action === 'reset') {
    if (error.status === 410) return 'This reset link is invalid, expired or already used. Request another link.';
    if (error.status === 409) return 'Choose a password different from your old website and game passwords.';
    if (error.status === 400) return 'Use a password of 10–256 characters.';
    return 'The reset could not be confirmed. Try signing in with your new password before requesting another link.';
  }
  if (action === 'create-alliance') {
    if (error.status === 409 && error.detail === 'Alliance name already in use') return 'That alliance name is already in use.';
    if (error.status === 409 && error.detail === 'Character already belongs to an alliance') return 'This character already belongs to an alliance.';
    if (error.status === 409) return 'A membership change is pending. Refresh before trying again.';
    if (error.status === 404) return 'This character is no longer available on your account.';
    if (error.status === 400) return 'Choose a nonblank alliance name of at most 64 characters.';
    return 'Alliance creation could not be confirmed. Refresh the alliance before trying again.';
  }
  if (error.status === 409) return 'Those credentials could not be used. Try another username or password.';
  if (error.status === 400) {
    if (action === 'verify') return 'This verification link is invalid, expired or already used. Sign in to request a new one.';
    if (action === 'email') return 'Check your email address, then try again.';
    return 'Check the email address, usernames and password requirements, then try again.';
  }
  if (action === 'email') return 'The email request could not be confirmed. Refresh your account details before trying again.';
  if (action === 'change') return 'The change could not be confirmed. Refresh account details or sign in again before retrying.';
  if (action === 'register') return 'Account creation could not be confirmed. Try signing in before submitting another registration.';
  if (action === 'logout') return 'Sign-out could not be confirmed. Try again.';
  return 'Could not contact Skynet. Please try again.';
}

function fillAccount(result) {
  // Treat server strings as text, never markup.
  byId('web-name').textContent = result.web_username;
  byId('game-name').textContent = result.game_username;
  byId('player-id').textContent = result.player_id;
  byId('change-form').elements.game_username.value = result.game_username;
  byId('email-status').textContent = result.email ? 'Verified: ' + result.email : 'No verified email address yet.';
  byId('pending-email').textContent = result.pending_email ? 'Waiting for verification: ' + result.pending_email : '';
  byId('pending-email').hidden = !result.pending_email;
  byId('email-form').elements.email.value = result.pending_email || result.email || '';
}

// The selector is a browser-only context, not a new login or a claim of
// authority. A later character operation must verify ownership on the server.
function clearAllianceControls() {
  byId('alliance-roster').hidden = true;
  byId('alliance-member-list').replaceChildren();
  byId('alliance-permission-editor').hidden = true;
  byId('alliance-permission-title').textContent = 'Member permissions';
  byId('alliance-permission-list').replaceChildren();
  byId('alliance-own-permissions').hidden = true;
  byId('alliance-own-permission-list').replaceChildren();
  byId('alliance-leave-controls').hidden = true;
  byId('alliance-admin-notice').hidden = true;
  byId('alliance-contributions').hidden = true;
  byId('alliance-contribution-status').textContent = '';
  byId('alliance-contribution-list').replaceChildren();
  byId('alliance-contribution-form').reset();
  byId('alliance-disband-controls').hidden = true;
  byId('alliance-invitations').hidden = true;
  byId('alliance-invite-section').hidden = true;
  byId('alliance-extra-status').hidden = true;
  byId('alliance-extra-status').textContent = '';
  byId('invitation-list').replaceChildren();
  byId('invitation-status').textContent = '';
  byId('alliance-find-results').replaceChildren();
  byId('alliance-find-status').textContent = '';
  byId('alliance-find-form').reset();
}

// The faction ID is cosmetic. Map only the three known VO nations to
// fixed classes; all names and guild tags are text, never HTML.
function factionClass(character) {
  const id = character && character.faction_id;
  if (id === 1 || id === '1') return 'faction-itani';
  if (id === 2 || id === '2') return 'faction-serco';
  if (id === 3 || id === '3') return 'faction-uit';
  return '';
}

const factionNames = { 'faction-itani': 'Itani', 'faction-serco': 'Serco', 'faction-uit': 'UIT' };

function characterText(character) {
  if (!character) return '';
  const tag = character.guild_tag;
  const validTag = typeof tag === 'string' && tag.length <= 32
    && !/[\x00-\x1f\x7f-\x9f\u2028\u2029\[\]]/.test(tag);
  return (validTag && tag ? '[' + tag + '] ' : '') + character.name;
}

function renderCharacterName(element, character, before = '', after = '') {
  const label = characterText(character);
  const faction = factionClass(character);
  if (!faction) {
    element.replaceChildren();
    element.textContent = before + label + after;
    return;
  }
  const name = document.createElement('span');
  name.className = faction;
  name.textContent = label;
  name.setAttribute('title', factionNames[faction]);
  element.replaceChildren(document.createTextNode(before), name, document.createTextNode(after));
}

function characterLabel(character, before = '', after = '') {
  const label = document.createElement('span');
  renderCharacterName(label, character, before, after);
  return label;
}

function renderAlliance(character) {
  clearAllianceControls();
  const status = byId('alliance-status');
  const form = byId('alliance-create-form');
  byId('alliance-info').hidden = !character;
  form.hidden = !character || character.alliance_id != null;
  renderCharacterName(byId('alliance-character'), character);
  byId('alliance-name').textContent = character ? (character.alliance_name || 'No alliance') : '';
  byId('alliance-role').textContent = character
    ? (character.alliance_role === 'administrator' ? 'Administrator'
      : character.alliance_role === 'member' ? 'Member' : 'None') : '';
  status.hidden = !!character;
  status.textContent = characterListUnavailable
    ? 'Characters could not be loaded. Refresh to try again.'
    : 'Sign in through the Skynet game plugin to link a character first.';
}

function renderCharacterList() {
  const list = byId('character-list');
  list.replaceChildren();
  list.hidden = !characterContexts.length;
  for (const character of characterContexts) {
    const row = document.createElement('li');
    row.className = 'character-row';
    const selected = String(character.id) === selectedCharacter;
    row.dataset.selected = String(selected);
    const label = document.createElement('div');
    label.className = 'character-label';
    const name = document.createElement('div');
    name.className = 'character-name';
    renderCharacterName(name, character);
    const faction = document.createElement('div');
    faction.className = 'character-faction';
    faction.textContent = factionNames[factionClass(character)] || 'Faction not yet reported';
    label.append(name, faction);
    row.append(label);
    if (selected) {
      const current = document.createElement('span');
      current.className = 'character-selected';
      current.textContent = 'Selected';
      row.append(current);
    } else {
      const button = document.createElement('button');
      button.type = 'button';
      button.className = 'secondary';
      button.textContent = 'Select';
      button.setAttribute('aria-label', 'Select ' + characterText(character) + ' (ID ' + character.id + ')');
      button.disabled = busy;
      button.addEventListener('click', () => {
        if (busy) return;
        selectCharacterContext(String(character.id));
      });
      row.append(button);
    }
    list.append(row);
  }
}

function renderCharacter() {
  clearSettings();
  const character = characterContexts.find(entry => String(entry.id) === selectedCharacter);
  byId('character-info').hidden = !character;
  byId('character-status').hidden = false;
  byId('character-status').textContent = characterListUnavailable
    ? 'Characters could not be loaded. Refresh to try again.'
    : character ? 'All characters linked to your account, including offline characters.'
      : 'No characters are linked yet. Sign in through the Skynet game plugin to add one.';
  renderCharacterName(byId('character-name'), character);
  byId('character-select').className = factionClass(character);
  renderCharacterList();
  byId('character-alliance').textContent = character ? (character.alliance_name || 'No alliance') : '';
  byId('character-role').textContent = character
    ? (character.alliance_role === 'administrator' ? 'Administrator'
      : character.alliance_role === 'member' ? 'Member' : 'None') : '';
  renderAlliance(character);
}

function setCharacters(list, unavailable = false) {
  characterContexts = list;
  characterListUnavailable = unavailable;
  const select = byId('character-select');
  select.replaceChildren();
  for (const character of list) {
    const option = document.createElement('option');
    option.value = String(character.id);
    option.className = factionClass(character);
    option.textContent = characterText(character) + (character.vo_character_id != null
      ? ' (VO ID ' + character.vo_character_id + ')' : ' (Skynet ID ' + character.id + ')');
    select.append(option);
  }
  if (!list.some(character => String(character.id) === selectedCharacter)) {
    selectedCharacter = list.length ? String(list[0].id) : undefined;
  }
  if (selectedCharacter === undefined) {
    const option = document.createElement('option');
    option.value = '';
    option.textContent = unavailable ? 'Unavailable' : 'No characters';
    select.append(option);
  }
  select.value = selectedCharacter || '';
  select.disabled = busy || list.length === 0;
  renderCharacter();
}

function allianceButton(label, callback, secondary = false) {
  const button = document.createElement('button');
  button.type = 'button';
  button.textContent = label;
  button.disabled = busy;
  if (secondary) button.className = 'secondary';
  button.addEventListener('click', () => run(callback));
  return button;
}

function allianceRow(text, ...buttons) {
  const row = document.createElement('div');
  row.className = 'alliance-row';
  const label = document.createElement('span');
  if (typeof text === 'string') label.textContent = text;
  else label.append(text);
  row.append(label, ...buttons);
  return row;
}

function allianceError(error) {
  if (error.status === 429) return 'Too many requests. Wait a little and try again.';
  const allowed = [
    'Alliance invitation permission required', 'Invitation not found', 'Target character not found',
    'Character not found on this account', 'Character already belongs to an alliance',
    'Target already belongs to this alliance', 'Invitation already exists', 'Membership change pending',
    'Character name required', 'Invalid target_character_id', 'Invalid invitation_id',
    'Alliance administrator required', 'Target is not a member of this alliance',
    'Character is not in an alliance', 'Cannot remove the administrator',
    'Cannot transfer administration to yourself',
    'Administrator cannot leave until administration is transferred',
    'Invalid permission', 'Unknown alliance permission', 'Administrator permissions are implicit',
    'Alliance membership changed; refresh', 'Target alliance not found',
    'Cannot contribute to your own alliance', 'Contribution offer already pending',
    'Contribution offer not found', 'Transfer administration before disbanding',
    'Resolve pending contribution offers before disbanding', 'Invalid disband disposition',
    'Alliance name must be nonblank and at most 64 characters'
  ];
  if (allowed.includes(error.detail)) return error.detail + '.';
  return 'Alliance request could not be confirmed. Refresh before trying again.';
}

async function allianceFailure(error, refresh = false) {
  if (error.status === 401) {
    show('login');
    message('Your website session has ended. Please sign in again.', 'error');
    return;
  }
  if (refresh && error.status !== 429 && !await readAccount({ expired: true, panel: 'alliance' })) return;
  message(allianceError(error), 'error');
}

async function changeInvitation(action, invitationId) {
  message();
  try {
    await api('/api/alliance/' + action, { character_id: selectedCharacter, invitation_id: invitationId });
    if (await readAccount({ expired: true, panel: 'alliance' })) {
      message(action === 'accept' ? 'Alliance joined.' : 'Invitation declined.');
    }
  } catch (error) {
    await allianceFailure(error, true);
  }
}

async function changeMembership(action, member = undefined) {
  const character = characterContexts.find(entry => String(entry.id) === selectedCharacter);
  if (!character || character.alliance_id == null) return;
  const prompt = action === 'leave'
    ? 'Leave ' + character.alliance_name + ' as ' + character.name + '?'
    : action === 'transfer'
      ? 'Transfer administration of ' + character.alliance_name + ' to ' + member.name + ' (ID ' + member.id + ')? '
        + 'You will become a regular member with default permissions. Only the new administrator can transfer administration back.'
      : 'Remove ' + member.name + ' (ID ' + member.id + ') from ' + character.alliance_name + '?';
  if (!window.confirm(prompt)) return;
  message();
  try {
    const fields = { character_id: selectedCharacter };
    if (action !== 'leave') fields.target_character_id = member.id;
    await api('/api/alliance/' + action, fields);
    if (await readAccount({ expired: true, panel: 'alliance' })) {
      message(action === 'leave' ? 'Alliance left.' : action === 'transfer' ? 'Administration transferred.' : 'Member removed.');
    }
  } catch (error) {
    await allianceFailure(error, true);
  }
}

function showPermissionEditor(result, member) {
  permissionEditor = { characterId: selectedCharacter, allianceId: String(result.alliance.id), memberId: String(member.id) };
  renderCharacterName(byId('alliance-permission-title'), member, 'Permissions: ', ' (ID ' + member.id + ')');
  const list = byId('alliance-permission-list');
  list.replaceChildren();
  const legend = document.createElement('legend');
  legend.textContent = 'Permissions';
  list.append(legend);
  for (const permission of result.alliance.permissions) {
    const label = document.createElement('label');
    label.className = 'permission-option';
    const control = document.createElement('input');
    control.type = 'checkbox';
    control.dataset.permission = permission;
    control.checked = member.permissions.includes(permission);
    control.disabled = busy;
    control.addEventListener('change', () => run(() => changePermission(member, permission, control.checked)));
    label.append(control, document.createTextNode(permissionLabel(permission)));
    list.append(label);
  }
  byId('alliance-permission-editor').hidden = false;
}

async function changePermission(member, permission, grant) {
  message();
  try {
    await api('/api/alliance/permission-' + (grant ? 'grant' : 'revoke'), {
      character_id: selectedCharacter, target_character_id: member.id, permission
    });
    if (await readAccount({ expired: true, panel: 'alliance' })) {
      message(permissionLabel(permission) + (grant ? ' granted.' : ' revoked.'));
    }
  } catch (error) {
    // Reload the authoritative grants even after an uncertain result.
    if (error.status === 401) {
      await allianceFailure(error);
    } else {
      await readAccount({ expired: true, panel: 'alliance' });
      if (!byId('alliance').hidden) message(allianceError(error), 'error');
    }
  }
}

// Contributions and disbanding use the alliance ID shown to the user.
async function changeContribution(action, fields, prompt, success) {
  const character = characterContexts.find(entry => String(entry.id) === selectedCharacter);
  if (!character || character.alliance_id == null || !window.confirm(prompt)) return;
  message();
  try {
    const result = await api('/api/alliance/' + action, {
      character_id: selectedCharacter, alliance_id: character.alliance_id, ...fields
    });
    if (await readAccount({ expired: true, panel: 'alliance' })) {
      message(typeof success === 'function' ? success(result) : success);
    }
  } catch (error) {
    await allianceFailure(error, true);
  }
}

async function loadContributions(alliance) {
  byId('alliance-contributions').hidden = false;
  try {
    const result = await api('/api/alliance/contribution-list', {
      character_id: selectedCharacter, alliance_id: alliance.id
    });
    const list = byId('alliance-contribution-list');
    for (const offer of result.offers) {
      const incoming = offer.direction === 'incoming';
      const label = (incoming ? 'From ' + offer.source_name : 'To ' + offer.target_name)
        + ' — ' + offer.state + (offer.state === 'accepted' ? ' (' + offer.copied + ' new scans copied)' : '');
      const buttons = [];
      if (offer.state === 'pending') {
        if (incoming) {
          buttons.push(allianceButton('Accept data', () => changeContribution('contribution-accept', { offer_id: offer.id },
            'Accept asteroid data from ' + offer.source_name + '? Existing scans will not be overwritten.',
            result => result.copied + ' new asteroid scans contributed.')));
          buttons.push(allianceButton('Decline', () => changeContribution('contribution-decline', { offer_id: offer.id },
            'Decline the offer from ' + offer.source_name + '?', 'Contribution declined.'), true));
        } else {
          buttons.push(allianceButton('Cancel offer', () => changeContribution('contribution-cancel', { offer_id: offer.id },
            'Cancel the offer to ' + offer.target_name + '?', 'Contribution cancelled.'), true));
        }
      }
      list.append(allianceRow(label, ...buttons));
    }
    byId('alliance-contribution-status').textContent = result.offers.length ? '' : 'No contribution offers.';
  } catch (error) {
    if (error.status === 401) throw error;
    byId('alliance-contribution-status').textContent = 'Contribution offers could not be loaded. Refresh to try again.';
  }
}

function disbandAlliance(disposition) {
  const character = characterContexts.find(entry => String(entry.id) === selectedCharacter);
  if (!character) return;
  const warning = disposition === 'public'
    ? 'Missing discoveries will become public and cannot be made private again.'
    : 'Any private scans not already contributed will be permanently lost.';
  return changeContribution('disband', { disposition },
    'Permanently disband ' + character.alliance_name + '? ' + warning
    + ' Standings, warranties, permissions and invitations will be deleted.',
    result => disposition === 'public' ? 'Alliance disbanded. ' + result.copied + ' new public scans.' : 'Alliance disbanded.');
}

function renderRoster(result) {
  const admin = result.alliance.role === 'administrator';
  const list = byId('alliance-member-list');
  for (const member of result.members) {
    const description = ' (ID ' + member.id + ') — '
      + (member.role === 'administrator' ? 'Administrator' : 'Member')
      + (String(member.id) === selectedCharacter ? ' (you)' : '');
    const buttons = [];
    if (admin && member.role === 'member' && String(member.id) !== selectedCharacter) {
      buttons.push(allianceButton('Permissions', () => showPermissionEditor(result, member), true));
      const remove = allianceButton('Remove', () => changeMembership('remove', member));
      remove.className = 'danger';
      buttons.push(allianceButton('Transfer administration', () => changeMembership('transfer', member), true), remove);
    }
    list.append(allianceRow(characterLabel(member, '', description), ...buttons));
  }
  byId('alliance-leave-controls').hidden = admin;
  byId('alliance-admin-notice').hidden = !admin || result.members.length === 1;
  byId('alliance-disband-controls').hidden = !admin || result.members.length !== 1;
  byId('alliance-roster').hidden = false;
  if (admin) {
    if (permissionEditor && permissionEditor.characterId === selectedCharacter
        && permissionEditor.allianceId === String(result.alliance.id)) {
      const member = result.members.find(entry => String(entry.id) === permissionEditor.memberId && entry.role === 'member');
      if (member) showPermissionEditor(result, member);
      else permissionEditor = undefined;
    } else {
      permissionEditor = undefined;
    }
  } else {
    permissionEditor = undefined;
    const ownList = byId('alliance-own-permission-list');
    for (const permission of result.alliance.permissions) {
      const li = document.createElement('li');
      li.textContent = permissionLabel(permission);
      ownList.append(li);
    }
    if (!result.alliance.permissions.length) {
      const li = document.createElement('li');
      li.textContent = 'No additional permissions.';
      ownList.append(li);
    }
    byId('alliance-own-permissions').hidden = false;
  }
}

async function loadAlliance() {
  clearAllianceControls();
  const character = characterContexts.find(entry => String(entry.id) === selectedCharacter);
  if (!character) return;
  // Invitations are independent of current membership. Always show the
  // inbox so an allied player can decline without leaving their alliance.
  try {
    const result = await api('/api/alliance/invitations', { character_id: selectedCharacter });
    const list = byId('invitation-list');
    for (const invitation of result.invitations) {
      const buttons = [];
      if (character.alliance_id == null) {
        buttons.push(allianceButton('Accept', () => changeInvitation('accept', invitation.id)));
      }
      buttons.push(allianceButton('Decline', () => changeInvitation('decline', invitation.id), true));
      list.append(allianceRow(characterLabel({ name: invitation.invited_by, faction_id: invitation.invited_by_faction_id,
        guild_tag: invitation.invited_by_guild_tag }, invitation.alliance_name + ' — invited by '), ...buttons));
    }
    byId('invitation-status').textContent = !result.invitations.length ? 'No pending invitations.'
      : character.alliance_id == null ? '' : 'Leave your current alliance before accepting an invitation.';
    byId('alliance-invitations').hidden = false;
  } catch (error) {
    if (error.status === 401) throw error;
    byId('invitation-status').textContent = 'Invitations could not be loaded. Refresh to try again.';
    byId('alliance-invitations').hidden = false;
  }
  if (character.alliance_id == null) return;
  try {
    const result = await api('/api/alliance/status', { character_id: selectedCharacter });
    if (!result.alliance || String(result.alliance.id) !== String(character.alliance_id)) {
      byId('alliance-extra-status').textContent = 'Membership changed. Refresh the alliance.';
      byId('alliance-extra-status').hidden = false;
      return;
    }
    renderRoster(result);
    byId('alliance-invite-section').hidden = !result.alliance.permissions.includes('invite');
    if (result.alliance.role === 'administrator') await loadContributions(result.alliance);
  } catch (error) {
    if (error.status === 401) throw error;
    byId('alliance-extra-status').textContent = 'Alliance details could not be loaded. Refresh to try again.';
    byId('alliance-extra-status').hidden = false;
  }
}

async function sendInvitation(targetId) {
  message();
  try {
    await api('/api/alliance/invite', { character_id: selectedCharacter, target_character_id: targetId });
    byId('alliance-find-results').replaceChildren();
    byId('alliance-find-status').textContent = '';
    byId('alliance-find-form').reset();
    message('Invitation sent.');
  } catch (error) {
    await allianceFailure(error, error.status === 403 || error.status === 404 || error.status === 503);
  }
}

// Settings are read from the server for the current browser context.
// Never show a default or the previous character's value after a failed read.
function clearSettings() {
  loadedSettings = undefined;
  for (const scope of ['account', 'character']) {
    const group = byId('settings-' + scope);
    group.hidden = true;
    group.disabled = true;
  }
  for (const name of Object.keys(settingFields)) byId('setting-' + name).checked = false;
  byId('settings-character-title').textContent = 'Character settings';
  byId('settings-status').textContent = '';
  byId('settings-status').hidden = true;
}

function settingsStatus(text) {
  byId('settings-status').textContent = text;
  byId('settings-status').hidden = !text;
}

function settingsBoolean(value) {
  if (value === true || value === 1) return true;
  if (value === false || value === 0) return false;
  throw new Error('Invalid settings response');
}

function renderSettings(result, character) {
  const expected = character ? String(character.id) : null;
  const returned = result && result.character_id != null ? String(result.character_id) : null;
  if (!result || returned !== expected || !result.account
      || (character ? !result.character : result.character !== null)) {
    throw new Error('Invalid settings context');
  }
  const values = {};
  for (const [name, setting] of Object.entries(settingFields)) {
    if (setting.scope === 'character' && !character) continue;
    values[name] = settingsBoolean(result[setting.scope][name]);
  }
  for (const [name, value] of Object.entries(values)) byId('setting-' + name).checked = value;
  loadedSettings = { playerId: currentPlayer, characterId: expected };
  byId('settings-account').hidden = false;
  byId('settings-account').disabled = false;
  if (character) {
    renderCharacterName(byId('settings-character-title'), character, 'Character settings: ', ' (ID ' + character.id + ')');
    byId('settings-character').hidden = false;
    byId('settings-character').disabled = false;
  }
}

async function loadSettings() {
  clearSettings();
  settingsStatus('Loading settings…');
  let character = characterContexts.find(entry => String(entry.id) === selectedCharacter);
  let contextNotice = characterListUnavailable
    ? 'Characters could not be loaded. Refresh to try again.'
    : character ? '' : 'Sign in through the game plugin to link a character and manage its settings.';
  try {
    let result;
    try {
      result = await api('/api/settings/get', character ? { character_id: String(character.id) } : {});
    } catch (error) {
      if (!character || error.status !== 404) throw error;
      // A stale character does not prevent managing account preferences.
      character = undefined;
      contextNotice = 'This character is no longer available. Refresh settings to update your characters.';
      result = await api('/api/settings/get', {});
    }
    renderSettings(result, character);
    settingsStatus(contextNotice);
    return true;
  } catch (error) {
    if (error.status === 401) throw error;
    clearSettings();
    settingsStatus(error.status === 429 ? 'Too many requests. Wait a little, then refresh settings.'
      : 'Settings could not be loaded. Refresh to try again.');
    return false;
  }
}

function settingsSessionEnded() {
  show('login');
  message('Your website session has ended. Please sign in again.', 'error');
}

async function changeSetting(name, checked) {
  const setting = settingFields[name];
  const context = loadedSettings;
  if (!context || context.playerId !== currentPlayer) return;
  const fields = { name, value: checked ? 1 : 0 };
  if (setting.scope === 'character') {
    if (!context.characterId || context.characterId !== selectedCharacter) return;
    fields.character_id = context.characterId;
  }
  message();
  let failure;
  try {
    await api('/api/settings/set', fields);
  } catch (error) {
    if (error.status === 401) { settingsSessionEnded(); return; }
    if (error.status === 429) {
      clearSettings();
      settingsStatus('Wait a little, then refresh settings before making another change.');
      message('Too many requests. Please try again later.', 'error');
      return;
    }
    failure = error;
  }
  try {
    const refreshed = await loadSettings();
    if (failure) {
      message('The change could not be confirmed. ' + (refreshed
        ? 'Current settings have been reloaded.' : 'Refresh settings before trying again.'), 'error');
    } else {
      message(setting.label + ' setting saved.' + (refreshed ? '' : ' Refresh settings to check current values.'));
    }
  } catch (error) {
    if (error.status === 401) settingsSessionEnded();
    else {
      clearSettings();
      settingsStatus('Settings could not be loaded. Refresh to try again.');
      message('Refresh settings before making another change.', 'error');
    }
  }
}

// The account flag only controls navigation. The database authorizes the
// account list independently every time it is requested.
function setAdminAccess(value) {
  hasAdminAccess = value === 1 || value === true;
  byId('nav-administration').hidden = !hasAdminAccess;
  if (!hasAdminAccess) clearAdministration();
}

function administrationStatus(text) {
  byId('admin-status').textContent = text;
  byId('admin-status').hidden = !text;
}

function clearAdministration() {
  byId('admin-accounts').replaceChildren();
  byId('admin-account-list').hidden = true;
  byId('admin-characters').replaceChildren();
  byId('admin-character-section').hidden = true;
  byId('admin-character-list').hidden = true;
  byId('admin-character-status').textContent = '';
  administrationStatus('');
}

function validAdminId(value) {
  return (Number.isSafeInteger(value) && value > 0 && value <= 999999999999999)
    || (typeof value === 'string' && /^[1-9][0-9]{0,14}$/.test(value));
}

function adminCharacterRow(character, account) {
  const row = document.createElement('tr');
  const name = document.createElement('td');
  renderCharacterName(name, character, '', ' (ID ' + character.id + ')');
  const owner = document.createElement('td');
  owner.textContent = (account.web_username ?? account.game_username) + ' (ID ' + account.player_id + ')';
  const identity = document.createElement('td');
  if (character.vo_character_id !== null) identity.textContent = String(character.vo_character_id);
  else {
    const form = document.createElement('form');
    form.className = 'admin-link-form';
    const input = document.createElement('input');
    input.type = 'text';
    input.inputMode = 'numeric';
    input.autocomplete = 'off';
    input.pattern = '[1-9][0-9]{0,14}';
    input.maxLength = 15;
    input.required = true;
    input.placeholder = 'VO character ID';
    input.setAttribute('aria-label', 'VO character ID for ' + character.name + ' (ID ' + character.id + ')');
    const button = document.createElement('button');
    button.type = 'submit';
    button.textContent = 'Link';
    form.append(input, button);
    form.addEventListener('submit', event => {
      event.preventDefault();
      if (busy || !hasAdminAccess || byId('administration').hidden) return;
      const value = input.value.trim();
      if (!validAdminId(value)) {
        message('Enter a positive VO character ID of up to 15 digits.', 'error');
        return;
      }
      if (!window.confirm('Link ' + character.name + ' (Skynet ID ' + character.id
          + ') to VO ID ' + value + '? Only confirm if this is the original character.')) return;
      run(() => linkAdminCharacter(character.id, value));
    });
    identity.append(form);
  }
  const status = document.createElement('td');
  const retired = character.retired_at !== null;
  status.textContent = retired ? 'Previously retired' : 'Active';
  if (retired) status.className = 'retired-status';
  const actions = document.createElement('td');
  const action = document.createElement('button');
  action.type = 'button';
  action.className = 'admin-character-action danger';
  action.textContent = 'Remove';
  action.setAttribute('aria-label', action.textContent + ' ' + character.name + ' (Skynet ID ' + character.id + ')');
  action.addEventListener('click', () => {
    if (busy || !hasAdminAccess || byId('administration').hidden) return;
    const who = character.name + ' (Skynet ID ' + character.id
      + (character.vo_character_id === null ? '' : ', VO ID ' + character.vo_character_id) + ')';
    const warning = 'Permanently remove ' + who + '? This ends game sessions and deletes the character record, '
      + 'alliance membership, permissions, invitations and character settings. The player account stays. '
      + 'A later login creates a new character. This cannot be undone.';
    if (!window.confirm(warning)) return;
    run(() => mutateAdminCharacter('remove', character.id));
  });
  actions.append(action);
  row.append(name, owner, identity, status, actions);
  return row;
}

function linkAdminCharacter(id, voId) {
  return mutateAdminCharacter('link', id, voId);
}

async function mutateAdminCharacter(action, id, voId) {
  message();
  clearAdministration();
  const linking = action === 'link';
  const pending = linking ? 'Linking' : 'Removing';
  administrationStatus(pending + ' character…');
  const fields = { character_id: String(id) };
  if (linking) fields.vo_character_id = voId;
  let failure;
  try {
    await api('/api/admin/character-' + action, fields);
  } catch (error) {
    if (error.status === 401) { settingsSessionEnded(); return; }
    if (error.status === 403) {
      setAdminAccess(false);
      show('account');
      message('Skynet administrator access is required.', 'error');
      return;
    }
    if (error.status === 429) {
      administrationStatus('Too many requests. Wait a little, then refresh accounts.');
      return;
    }
    failure = error;
  }
  await readAccount({ expired: true, panel: 'administration' });
  if (byId('administration').hidden) return;
  if (failure) {
    const expected = ['Character not found', 'Character already linked to a different VO ID', 'VO character ID already linked',
      'Invalid character ID', 'Invalid VO character ID', 'Transfer alliance administration before removal', 'Membership change pending'];
    message(expected.includes(failure.detail) ? failure.detail
      : 'The change could not be confirmed. Check the current character list before retrying.', 'error');
  } else {
    const complete = linking ? 'Character link saved.' : 'Character removed.';
    message(complete + (byId('admin-character-list').hidden ? ' Refresh accounts to check the saved change.' : ''));
  }
}

function renderAdministration(result) {
  // Validate the complete snapshot before revealing any rows.
  const accounts = result?.accounts;
  if (!Array.isArray(accounts) || !accounts.every(account => account
      && ((Number.isSafeInteger(account.player_id) && account.player_id > 0)
        || (typeof account.player_id === 'string' && /^[1-9][0-9]*$/.test(account.player_id)))
      && (account.web_username === null || typeof account.web_username === 'string')
      && typeof account.game_username === 'string'
      && [0, 1, false, true].includes(account.is_admin))) {
    throw new Error('Invalid administrator accounts response');
  }
  if (!accounts.some(account => String(account.player_id) === String(currentPlayer)
      && (account.is_admin === 1 || account.is_admin === true))) {
    throw new Error('Invalid administrator context');
  }
  const owners = new Map(accounts.map(account => [String(account.player_id), account]));
  const characters = result?.characters;
  if (!Array.isArray(characters) || !characters.every(character => character
      && validAdminId(character.id) && owners.has(String(character.player_id))
      && typeof character.name === 'string'
      && (character.vo_character_id === null || validAdminId(character.vo_character_id))
      && (character.retired_at === null || validAdminId(character.retired_at)))) {
    throw new Error('Invalid administrator characters response');
  }
  const characterRows = characters.map(character => adminCharacterRow(character, owners.get(String(character.player_id))));
  const rows = accounts.map(account => {
    const admin = account.is_admin === 1 || account.is_admin === true;
    const row = document.createElement('tr');
    const values = [account.player_id, account.web_username ?? 'Not linked',
      account.game_username, admin ? 'Administrator' : 'Player'];
    for (const [index, value] of values.entries()) {
      const cell = document.createElement('td');
      cell.textContent = String(value);
      if (admin && index === 3) cell.className = 'admin-role';
      row.append(cell);
    }
    return row;
  });
  byId('admin-accounts').replaceChildren(...rows);
  byId('admin-account-list').hidden = false;
  byId('admin-characters').replaceChildren(...characterRows);
  byId('admin-character-section').hidden = false;
  byId('admin-character-list').hidden = characters.length === 0;
  const retired = characters.filter(character => character.retired_at !== null).length;
  const unlinked = characters.filter(character => character.vo_character_id === null && character.retired_at === null).length;
  byId('admin-character-status').textContent = characters.length
    ? (characters.length - retired) + ' active, ' + retired + ' previously retired, ' + unlinked + ' awaiting a VO ID'
    : 'No registered characters.';
  administrationStatus(accounts.length + (accounts.length === 1 ? ' registered account' : ' registered accounts'));
}

async function loadAdministration() {
  clearAdministration();
  administrationStatus('Loading accounts…');
  try {
    renderAdministration(await api('/api/admin/accounts'));
    return true;
  } catch (error) {
    clearAdministration();
    if (error.status === 401) throw error;
    if (error.status === 403) {
      setAdminAccess(false);
      return false;
    }
    administrationStatus(error.status === 429 ? 'Too many requests. Wait a little, then refresh accounts.'
      : 'Accounts could not be loaded. Refresh to try again.');
    return true;
  }
}

async function readAccount({ expired = false, panel = 'account' } = {}) {
  // Never keep the previous privileged list on screen during a recheck.
  clearAdministration();
  if (!byId('administration').hidden) administrationStatus('Checking administrator access…');
  try {
    const details = await api('/api/account');
    if (currentPlayer !== details.player_id) selectedCharacter = undefined;
    currentPlayer = details.player_id;
    setAdminAccess(details.is_admin);
    fillAccount(details);
    try {
      const result = await api('/api/account/characters');
      setCharacters(result.characters);
    } catch (error) {
      if (error.status === 401) throw error;
      setCharacters([], true);
    }
    if (panel === 'alliance') await loadAlliance();
    if (panel === 'settings') await loadSettings();
    if (panel === 'administration') {
      if (!hasAdminAccess || !await loadAdministration()) {
        show('account');
        message('Skynet administrator access is required.', 'error');
        return true;
      }
    }
    show(panel);
    return true;
  } catch (error) {
    if (error.status === 401) {
      show('login');
      if (expired) message('Your website session has ended. Please sign in again.', 'error');
    } else {
      show('loading');
      byId('loading-title').textContent = 'Account unavailable';
      byId('retry').hidden = false;
      message(errorText(error, 'details'), 'error');
    }
    return false;
  }
}

async function run(action) {
  if (busy) return;
  setBusy(true);
  try { await action(); } finally { setBusy(false); }
}

function switchTo(panel) {
  if (busy) return;
  message();
  show(panel);
}

function submit(form, handler) {
  form.addEventListener('submit', event => {
    event.preventDefault();
    if (busy) return;
    const fields = Object.fromEntries(new FormData(form));
    handler(fields);
  });
}

submit(byId('login-form'), fields => run(async () => {
  message();
  clearPasswords();
  try {
    await api('/api/account/login', fields);
    await readAccount({ expired: true });
  } catch (error) { message(errorText(error, 'login'), 'error'); }
}));

// A reset request always displays the same acknowledgement.
submit(byId('forgot-form'), fields => run(async () => {
  message();
  try {
    await api('/api/account/password/request', fields);
    byId('login-form').elements.username.value = fields.username;
    byId('forgot-form').reset();
    show('login');
    message('If those details match a verified account, a password reset link will be sent. Check your inbox and junk folder.');
  } catch (error) { message(errorText(error, 'forgot'), 'error'); }
}));

submit(byId('reset-form'), fields => {
  if (!resetToken) return;
  if (fields.web_password !== fields.confirm_password) {
    message('The website password confirmation does not match.', 'error');
    return;
  }
  run(async () => {
    message();
    clearPasswords();
    try {
      await api('/api/account/password/reset', { token: resetToken, web_password: fields.web_password });
      resetToken = undefined;
      show('login');
      message('Website password reset. Sign in with your new password.');
    } catch (error) {
      if (error.status === 410) {
        resetToken = undefined;
        show('forgot');
      }
      message(errorText(error, 'reset'), 'error');
    }
  });
});

submit(byId('register-form'), fields => {
  if (fields.web_password !== fields.confirm_password) {
    message('The website password confirmation does not match.', 'error');
    return;
  }
  if (fields.web_password === fields.game_password) {
    message('Choose different website and game passwords.', 'error');
    return;
  }
  delete fields.confirm_password;
  run(async () => {
    message();
    clearPasswords();
    try {
      const result = await api('/api/account/register', fields);
      byId('register-form').reset();
      byId('login-form').elements.username.value = fields.web_username;
      show('login');
      message(result && result.verification_queued
        ? 'Account created. Check your email for the verification link, or sign in to request another.'
        : 'Account created. Sign in and request an email verification link in your account settings.');
    } catch (error) { message(errorText(error, 'register'), 'error'); }
  });
});

submit(byId('email-form'), fields => run(async () => {
  message();
  clearPasswords();
  try {
    const result = await api('/api/account/email', fields);
    if (await readAccount({ expired: true })) message(result.verification_queued
      ? 'Verification email requested. Check your inbox and junk folder.'
      : 'Email address saved as pending, but the message could not be queued. Try again later.');
  } catch (error) {
    if (error.status === 401) {
      show('login');
      message('Your website session has ended. Please sign in again.', 'error');
    } else message(errorText(error, 'email'), 'error');
  }
}));

byId('verify-confirm').addEventListener('click', () => run(async () => {
  if (!verificationToken) return;
  message();
  try {
    await api('/api/account/email/verify', { token: verificationToken });
    verificationToken = undefined;
    await readAccount();
    message('Email address verified.');
  } catch (error) {
    if (error.status === 400) {
      verificationToken = undefined;
      await readAccount();
    }
    message(errorText(error, 'verify'), 'error');
  }
}));
byId('verify-cancel').addEventListener('click', () => run(async () => {
  verificationToken = undefined;
  message();
  await readAccount();
}));

submit(byId('change-form'), fields => {
  if (fields.web_password === fields.game_password) {
    message('Choose a game password different from your website password.', 'error');
    return;
  }
  run(async () => {
    message();
    clearPasswords();
    try {
      await api('/api/account/game-credentials', fields);
      if (await readAccount({ expired: true })) message('Game credentials updated. Use the new login in the game.');
      else message('The change was accepted. Sign in again or refresh account details to verify it.');
    } catch (error) {
      if (error.status === 401) {
        show('login');
        message('Your website session has ended. Sign in again and check account details before retrying.', 'error');
      } else {
        message(errorText(error, 'change'), 'error');
      }
    }
  });
});

byId('logout').addEventListener('click', () => run(async () => {
  message();
  clearPasswords();
  clearAdministration();
  if (!byId('administration').hidden) administrationStatus('Signing out…');
  try {
    await api('/api/account/logout', {});
    for (const form of forms) form.reset();
    show('login');
    message('Signed out.');
  } catch (error) {
    if (!byId('administration').hidden) administrationStatus('Refresh accounts to reload the list.');
    message(errorText(error, 'logout'), 'error');
  }
}));
function selectCharacterContext(id) {
  // Browser context only: never changes a game connection.
  if (busy || !characterContexts.some(character => String(character.id) === id)) return;
  permissionEditor = undefined;
  selectedCharacter = id;
  byId('character-select').value = id;
  byId('alliance-create-form').reset();
  message();
  renderCharacter();
  if (!byId('alliance').hidden) run(async () => {
    try { await loadAlliance(); }
    catch (error) { await allianceFailure(error); }
  });
  if (!byId('settings').hidden) run(async () => {
    try { await loadSettings(); }
    catch (error) { if (error.status === 401) settingsSessionEnded(); }
  });
}
byId('character-select').addEventListener('change', () => selectCharacterContext(byId('character-select').value));
for (const view of consoleViews) {
  byId('nav-' + view).addEventListener('click', () => run(async () => {
    message();
    await readAccount({ expired: true, panel: view });
  }));
}
for (const name of Object.keys(settingFields)) {
  const control = byId('setting-' + name);
  control.addEventListener('change', () => run(() => changeSetting(name, control.checked)));
}
byId('refresh-settings').addEventListener('click', () => run(async () => {
  message();
  await readAccount({ expired: true, panel: 'settings' });
}));
byId('refresh-administration').addEventListener('click', () => run(async () => {
  message();
  await readAccount({ expired: true, panel: 'administration' });
}));
byId('refresh-characters').addEventListener('click', () => run(async () => {
  message();
  await readAccount({ expired: true, panel: 'characters' });
}));
byId('alliance-permission-close').addEventListener('click', () => {
  permissionEditor = undefined;
  byId('alliance-permission-editor').hidden = true;
  byId('alliance-permission-list').replaceChildren();
});
byId('alliance-leave').addEventListener('click', () => run(() => changeMembership('leave')));
byId('alliance-contribute-public').addEventListener('click', () => run(() =>
  changeContribution('contribute-public', {}, 'Make missing private asteroid discoveries public? This cannot be undone.',
    result => result.copied + ' new public asteroid scans contributed.')));
byId('alliance-disband-public').addEventListener('click', () => run(() => disbandAlliance('public')));
byId('alliance-disband-discard').addEventListener('click', () => run(() => disbandAlliance('discard')));
submit(byId('alliance-contribution-form'), fields => run(() =>
  changeContribution('contribution-offer', { name: fields.name }, 'Offer the private asteroid collection to ' + fields.name
    + '? The receiving administrator must accept before any data is copied.', 'Contribution offer sent.')));

byId('refresh-alliance').addEventListener('click', () => run(async () => {
  message();
  await readAccount({ expired: true, panel: 'alliance' });
}));
submit(byId('alliance-find-form'), fields => run(async () => {
  message();
  const results = byId('alliance-find-results');
  results.replaceChildren();
  byId('alliance-find-status').textContent = '';
  try {
    const found = await api('/api/alliance/find-character', { character_id: selectedCharacter, name: fields.name });
    const characters = found.characters.filter(character => String(character.id) !== selectedCharacter);
    for (const character of characters) {
      results.append(allianceRow(characterLabel(character, '', ' (ID ' + character.id + ')'),
        allianceButton('Invite', () => sendInvitation(character.id))));
    }
    byId('alliance-find-status').textContent = characters.length ? '' : 'No matching characters found.';
  } catch (error) {
    await allianceFailure(error);
  }
}));
submit(byId('alliance-create-form'), fields => run(async () => {
  message();
  const character = characterContexts.find(entry => String(entry.id) === selectedCharacter);
  if (!character || character.alliance_id != null) return;
  try {
    await api('/api/alliance/create', { character_id: selectedCharacter, name: fields.name });
    byId('alliance-create-form').reset();
    if (await readAccount({ expired: true, panel: 'alliance' })) message('Alliance created.');
  } catch (error) {
    if (error.status === 401) {
      show('login');
      message('Your website session has ended. Please sign in again.', 'error');
      return;
    }
    // A stale context or an uncertain write must be refreshed before retry.
    if (error.status !== 400 && error.status !== 403 && error.status !== 429) {
      if (!await readAccount({ expired: true, panel: 'alliance' })) return;
    }
    message(errorText(error, 'create-alliance'), 'error');
  }
}));
byId('show-forgot').addEventListener('click', () => {
  if (busy) return;
  byId('forgot-form').elements.username.value = byId('login-form').elements.username.value;
  switchTo('forgot');
});
byId('forgot-cancel').addEventListener('click', () => switchTo('login'));
byId('reset-cancel').addEventListener('click', () => {
  if (busy) return;
  resetToken = undefined;
  switchTo('login');
});
byId('show-register').addEventListener('click', () => switchTo('register'));
byId('show-login').addEventListener('click', () => switchTo('login'));
byId('retry').addEventListener('click', () => run(async () => {
  message();
  await readAccount();
}));
byId('refresh').addEventListener('click', () => run(async () => {
  message();
  await readAccount({ expired: true });
}));

// Re-check the cookie after browser back/forward restoration. Never rely on
// a restored dashboard as proof of a current session.
window.addEventListener('pageshow', event => {
  if (event.persisted) {
    clearPasswords();
    setAdminAccess(false);
    window.location.reload();
  }
});
// Links place the secret in the fragment, which is not sent in an HTTP URL.
// Remove it immediately and wait for an intentional click before redeeming.
window.addEventListener('hashchange', () => {
  if (/^#(?:verify|reset)=[0-9a-f]{64}$/.test(window.location.hash)) window.location.reload();
});
const recovery = /^#(verify|reset)=([0-9a-f]{64})$/.exec(window.location.hash);
if (recovery) {
  history.replaceState(null, '', '/');
  if (recovery[1] === 'verify') {
    verificationToken = recovery[2];
    show('verify');
  } else {
    resetToken = recovery[2];
    show('reset');
  }
} else {
  show('loading');
  run(() => readAccount());
}
JS

my %assets = (
    '/' => ['text/html; charset=utf-8', $html],
    '/assets/account.css' => ['text/css; charset=utf-8', $css],
    '/assets/account.js' => ['application/javascript; charset=utf-8', $js],
);

# The caller receives only an exact, fixed route and its static content.
sub asset ($path) { return $assets{$path} }

1;
