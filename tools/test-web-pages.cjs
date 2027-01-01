// Optional UI smoke test. Run from the repository root with Playwright and
// Chromium installed. API responses are fixtures; t/24 tests the real API.
'use strict';
const { chromium } = require('playwright');
const { execFileSync } = require('node:child_process');
const assert = require('node:assert/strict');

const base = 'https://skynet.test';
function asset(path) {
  return execFileSync('perl', ['-Ilib', '-MSkynet::Web::Pages', '-e',
    'print Skynet::Web::Pages::asset($ARGV[0])->[1]', path]);
}
const assets = {
  '/': ['text/html; charset=utf-8', asset('/')],
  '/assets/account.js': ['application/javascript; charset=utf-8', asset('/assets/account.js')],
  '/assets/account.css': ['text/css; charset=utf-8', asset('/assets/account.css')]
};
const csp = "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; form-action 'none'; base-uri 'none'; frame-ancestors 'none'";
const valid = {
  web_username: 'WebPilot', web_password: 'website password test',
  game_username: 'GamePilot', game_password: 'game password test', email: 'pilot@example.org'
};
let loggedIn = false, registered = false, gameUsername = valid.game_username;
let writes = 0, failChange = false, failLogout = false;
let verifiedEmail = null, pendingEmail = valid.email;
let websitePassword = valid.web_password;
let characters = [];
const accountSettings = { show_public_chat: 1, show_alliance_chat: 1 };
const characterSettings = new Map();
const settingWrites = [];
let failSettingsRead = false, failSettingsWrite = false;
let globalAdmin = 0, failAdminList = 0;
const adminCharacters = [{ id: 11, player_id: 7, name: "Test Pilot", vo_character_id: null, retired_at: null }];
let invitations = [{ id: 21, alliance_id: 7, alliance_name: "Other Alliance", invited_by: "Other Pilot" }];
let traderInvitations = [];
let contributions = [];
const allPermissions = ['invite', 'asteroid_read', 'standing_read'];

(async () => {
  const browser = await chromium.launch({
    ...(process.env.SKYNET_CHROMIUM ? { executablePath: process.env.SKYNET_CHROMIUM } : {})
  });
  try {
    const page = await browser.newPage({ viewport: { width: 1100, height: 860 } });
    const errors = [];
    page.on('pageerror', error => errors.push(error.message));
    await page.route(base + '/**', async route => {
      const req = route.request();
      const path = new URL(req.url()).pathname;
      if (assets[path]) {
        const [contentType, body] = assets[path];
        return route.fulfill({ status: 200, contentType, body, headers: {
          'content-security-policy': csp, 'cache-control': 'no-store',
          'x-content-type-options': 'nosniff'
        } });
      }
      const answer = (status, result = {}, error = undefined) => route.fulfill({
        status, contentType: 'application/json',
        body: JSON.stringify({ ok: status < 400 ? 1 : 0, result, error })
      });
      if (path === '/api/account' && req.method() === 'GET') {
        if (!loggedIn) return answer(401);
        return answer(200, { player_id: 7, web_username: valid.web_username, game_username: gameUsername, email: verifiedEmail, pending_email: pendingEmail, is_admin: globalAdmin });
      }
      if (path === '/api/admin/accounts' && req.method() === 'GET') {
        if (!loggedIn) return answer(401);
        if (failAdminList) return answer(failAdminList);
        if (!globalAdmin) return answer(403);
        return answer(200, { accounts: [
          { player_id: 7, web_username: valid.web_username, game_username: gameUsername, is_admin: 1 },
          { player_id: 8, web_username: 'OtherWeb', game_username: 'OtherGame', is_admin: 0 },
          { player_id: 9, web_username: null, game_username: 'DevPilot', is_admin: 0 }
        ], characters: adminCharacters });
      }
      if (path === '/api/account/characters' && req.method() === 'GET') {
        return loggedIn ? answer(200, { characters }) : answer(401);
      }
      assert.equal(req.method(), 'POST');
      const headers = req.headers();
      assert.equal(headers['x-skynet-csrf'], '1');
      assert.equal(headers['content-type'], 'application/json');
      assert.equal(headers.origin, base);
      const fields = req.postDataJSON();
      ++writes;
      if (path === '/api/account/register') {
        assert.deepEqual(fields, valid);
        registered = true;
        return answer(201, { verification_queued: 1 });
      }
      if (path === '/api/account/login') {
        if (!registered || fields.username !== valid.web_username || fields.password !== websitePassword) return answer(401);
        loggedIn = true;
        return answer(200);
      }
      if (path === '/api/admin/character-link') {
        if (!loggedIn) return answer(401);
        if (!globalAdmin) return answer(403);
        assert.deepEqual(Object.keys(fields).sort(), ['character_id', 'vo_character_id']);
        const character = adminCharacters.find(row => String(row.id) === fields.character_id);
        assert.ok(character && character.vo_character_id === null);
        character.vo_character_id = Number(fields.vo_character_id);
        return answer(200);
      }
      if (path === '/api/admin/character-remove') {
        if (!loggedIn) return answer(401);
        if (!globalAdmin) return answer(403);
        assert.deepEqual(Object.keys(fields), ['character_id']);
        const index = adminCharacters.findIndex(row => String(row.id) === fields.character_id);
        if (index < 0) return answer(404);
        adminCharacters.splice(index, 1);
        return answer(200);
      }
      if (path === '/api/settings/get') {
        if (!loggedIn) return answer(401);
        assert.ok(Object.keys(fields).every(key => key === 'character_id'));
        if (failSettingsRead) return answer(503);
        const character = characters.find(entry => String(entry.id) === fields.character_id);
        if (fields.character_id && !character) return answer(404);
        return answer(200, { account: accountSettings, character_id: character ? character.id : null,
          character: character ? { show_target_standing: characterSettings.get(character.id) ?? 1 } : null });
      }
      if (path === '/api/settings/set') {
        if (!loggedIn) return answer(401);
        assert.ok(fields.value === 0 || fields.value === 1);
        settingWrites.push(fields);
        if (failSettingsWrite) return answer(503);
        if (fields.name === 'show_target_standing') {
          assert.deepEqual(Object.keys(fields).sort(), ['character_id', 'name', 'value']);
          const character = characters.find(entry => String(entry.id) === fields.character_id);
          if (!character) return answer(404);
          characterSettings.set(character.id, fields.value);
        } else {
          assert.ok(Object.hasOwn(accountSettings, fields.name));
          assert.deepEqual(Object.keys(fields).sort(), ['name', 'value']);
          accountSettings[fields.name] = fields.value;
        }
        return answer(200);
      }
      if (path === '/api/alliance/status') {
        const character = characters.find(entry => String(entry.id) === fields.character_id);
        return answer(200, { alliance: character.alliance_id == null ? null : {
          id: character.alliance_id, name: character.alliance_name, role: character.alliance_role,
          permissions: character.alliance_role === 'administrator' ? allPermissions : (character.permissions || [])
        }, members: character.alliance_id == null ? [] : characters
          .filter(entry => entry.alliance_id === character.alliance_id)
          .map(entry => ({ id: entry.id, name: entry.name, role: entry.alliance_role,
            ...(character.alliance_role === 'administrator' ? { permissions: entry.alliance_role === 'administrator'
              ? allPermissions : (entry.permissions || []) } : {}) })) });
      }
      if (path === '/api/alliance/contribution-list') {
        const actor = characters.find(entry => String(entry.id) === fields.character_id);
        assert.equal(actor.alliance_role, 'administrator');
        assert.equal(fields.alliance_id, actor.alliance_id);
        return answer(200, { offers: contributions.filter(offer =>
          offer.source_name === actor.alliance_name || offer.target_name === actor.alliance_name).map(offer => ({
            ...offer, direction: offer.source_name === actor.alliance_name ? 'outgoing' : 'incoming'
          })) });
      }
      if (path === '/api/alliance/contribution-offer') {
        assert.deepEqual(fields, { character_id: '12', alliance_id: 6, name: 'ITO' });
        contributions = [{ id: 41, state: 'pending', copied: 0, source_name: 'Traders', target_name: 'ITO' }];
        return answer(200);
      }
      if (path === '/api/alliance/contribution-accept') {
        assert.equal(fields.character_id, '11');
        assert.equal(fields.offer_id, 41);
        contributions[0].state = 'accepted';
        contributions[0].copied = 3;
        return answer(200, { copied: 3 });
      }
      if (path === '/api/alliance/disband') {
        assert.deepEqual(fields, { character_id: '12', alliance_id: 6, disposition: 'discard' });
        assert.equal(contributions[0].state, 'accepted');
        Object.assign(characters.find(entry => entry.id === 12), { alliance_id: null, alliance_name: null, alliance_role: null });
        contributions = [];
        return answer(200, { copied: 0 });
      }
      if (path === '/api/alliance/permission-grant' || path === '/api/alliance/permission-revoke') {
        assert.deepEqual(fields, { character_id: '11', target_character_id: 13, permission: 'invite' });
        const member = characters.find(entry => entry.id === 13);
        if (path.endsWith('grant')) member.permissions.push('invite');
        else member.permissions = member.permissions.filter(permission => permission !== 'invite');
        return answer(200);
      }
      if (path === '/api/alliance/invitations') {
        return answer(200, { invitations: fields.character_id === '13' ? invitations : fields.character_id === '12' ? traderInvitations : [] });
      }
      if (path === '/api/alliance/find-character') {
        assert.equal(fields.character_id, '11');
        assert.ok(['Explorer', 'Trader'].includes(fields.name));
        return answer(200, { characters: [{ id: fields.name === 'Explorer' ? 13 : 12, name: fields.name }] });
      }
      if (path === '/api/alliance/invite') {
        if (fields.target_character_id === 12) {
          assert.deepEqual(fields, { character_id: '11', target_character_id: 12 });
          assert.equal(characters.find(entry => entry.id === 12).alliance_id, 6);
          traderInvitations.push({ id: 23, alliance_id: 5, alliance_name: 'ITO', invited_by: 'Miner' });
          return answer(201, { invitation: { id: 23, alliance_id: 5, character_id: 12 } });
        }
        assert.deepEqual(fields, { character_id: '11', target_character_id: 13 });
        invitations.push({ id: 22, alliance_id: 5, alliance_name: 'ITO', invited_by: 'Miner' });
        return answer(201, { invitation: { id: 22, alliance_id: 5, character_id: 13 } });
      }
      if (path === '/api/alliance/decline') {
        if (fields.character_id === '12') {
          assert.deepEqual(fields, { character_id: '12', invitation_id: 23 });
          traderInvitations = [];
          return answer(200);
        }
        assert.deepEqual(fields, { character_id: '13', invitation_id: 21 });
        invitations = invitations.filter(entry => entry.id !== 21);
        return answer(200);
      }
      if (path === '/api/alliance/accept') {
        assert.deepEqual(fields, { character_id: '13', invitation_id: 22 });
        const character = characters.find(entry => entry.id === 13);
        assert.equal(character.alliance_id, null);
        Object.assign(character, { alliance_id: 5, alliance_name: 'ITO', alliance_role: 'member', permissions: ['asteroid_read', 'standing_read'] });
        invitations = [];
        return answer(200, { alliance: { id: 5, name: 'ITO', role: 'member', admin_character_id: 11 } });
      }
      if (path === '/api/alliance/leave') {
        assert.deepEqual(fields, { character_id: '13' });
        const character = characters.find(entry => entry.id === 13);
        assert.equal(character.alliance_role, 'member');
        Object.assign(character, { alliance_id: null, alliance_name: null, alliance_role: null });
        return answer(200);
      }
      if (path === '/api/alliance/transfer') {
        const actor = characters.find(entry => String(entry.id) === fields.character_id);
        const target = characters.find(entry => entry.id === fields.target_character_id);
        assert.equal(actor.alliance_role, 'administrator');
        assert.equal(target.alliance_role, 'member');
        assert.equal(actor.alliance_id, target.alliance_id);
        actor.alliance_role = 'member';
        actor.permissions = ['asteroid_read', 'standing_read'];
        target.alliance_role = 'administrator';
        target.permissions = [];
        return answer(200);
      }
      if (path === '/api/alliance/remove') {
        assert.deepEqual(fields, { character_id: '11', target_character_id: 13 });
        const character = characters.find(entry => entry.id === 13);
        assert.equal(character.alliance_role, 'member');
        Object.assign(character, { alliance_id: null, alliance_name: null, alliance_role: null });
        return answer(200);
      }
      if (path === '/api/alliance/create') {
        assert.equal(loggedIn, true);
        assert.deepEqual(Object.keys(fields).sort(), ['character_id', 'name']);
        assert.equal(fields.character_id, '12');
        const character = characters.find(entry => String(entry.id) === fields.character_id);
        assert.equal(character.alliance_id, null);
        if (fields.name === 'ITO') return answer(409, {}, 'Alliance name already in use');
        assert.equal(fields.name, 'Traders');
        Object.assign(character, { alliance_id: 6, alliance_name: fields.name, alliance_role: 'administrator' });
        return answer(201, { alliance: { id: 6, name: fields.name, admin_character_id: 12, role: 'administrator' } });
      }
      if (path === '/api/account/email') {
        assert.equal(fields.web_password, valid.web_password);
        pendingEmail = fields.email;
        return answer(200, { verification_queued: 1 });
      }
      if (path === '/api/account/email/verify') {
        assert.equal(fields.token, 'a'.repeat(64));
        verifiedEmail = pendingEmail;
        pendingEmail = null;
        return answer(200);
      }
      if (path === '/api/account/password/request') {
        assert.deepEqual(fields, { username: valid.web_username, email: valid.email });
        return answer(200);
      }
      if (path === '/api/account/password/reset') {
        assert.equal(fields.token, 'b'.repeat(64));
        assert.equal(fields.web_password, 'replacement website password');
        websitePassword = fields.web_password;
        pendingEmail = null;
        loggedIn = false;
        return answer(200);
      }
      if (path === '/api/account/game-credentials') {
        assert.equal(fields.web_password, valid.web_password);
        assert.equal(fields.game_password, 'next game password test');
        if (failChange) return answer(503);
        gameUsername = fields.game_username;
        return answer(200);
      }
      if (path === '/api/account/logout') {
        assert.deepEqual(fields, {});
        if (failLogout) return answer(503);
        loggedIn = false;
        return answer(200);
      }
      return answer(404);
    });
    const visible = loc => loc.waitFor({ state: 'visible' });
    const text = async (selector, expected) => {
      await page.waitForFunction(([sel, value]) => document.querySelector(sel).textContent.includes(value), [selector, expected]);
    };
    const fill = async (form, values) => {
      for (const [name, value] of Object.entries(values)) {
        await page.locator(form + ' [name="' + name + '"]').fill(value);
      }
    };
    await page.goto(base + '/');
    await visible(page.locator('#login'));
    await page.locator('#show-register').click();
    await fill('#register-form', { ...valid, confirm_password: 'incorrect confirmation' });
    await page.locator('#register-form button[type=submit]').click();
    await text('#notice', 'confirmation does not match');
    assert.equal(writes, 0);
    await fill('#register-form', { confirm_password: valid.web_password, game_password: valid.web_password });
    await page.locator('#register-form button[type=submit]').click();
    await text('#notice', 'different website and game');
    assert.equal(writes, 0);
    await fill('#register-form', { game_password: valid.game_password });
    await page.locator('#register-form button[type=submit]').click();
    await text('#notice', 'Account created');
    assert.equal(await page.locator('#login-form [name=username]').inputValue(), valid.web_username);
    await fill('#login-form', { password: 'incorrect' });
    await page.locator('#login-form button[type=submit]').click();
    await text('#notice', 'incorrect');
    assert.equal(await page.locator('#login-form [name=password]').inputValue(), '');
    await fill('#login-form', { password: valid.web_password });
    await page.locator('#login-form button[type=submit]').click();
    await visible(page.locator('#account'));
    await text('#game-name', 'GamePilot');
    await text('#web-name', 'WebPilot');
    await text('#player-id', '7');
    await visible(page.locator('#console-nav'));
    assert.equal(await page.locator('#character-select').isDisabled(), true);
    assert.equal(await page.locator('#nav-administration').isVisible(), false);
    globalAdmin = 1;
    await page.locator('#refresh').click();
    await visible(page.locator('#nav-administration'));
    await page.locator('#nav-administration').click();
    await visible(page.locator('#administration'));
    await visible(page.locator('#admin-account-list'));
    assert.equal(await page.locator('#admin-accounts tr').count(), 3);
    await text('#admin-accounts', 'OtherWeb');
    await text('#admin-accounts', 'Not linked');
    await text('#admin-accounts', 'Administrator');
    assert.equal(await page.locator('#character-context').isVisible(), false);
    await visible(page.locator('#admin-character-list'));
    await text('#admin-character-status', '1 awaiting a VO ID');
    await page.locator('#admin-characters input').fill('12345');
    page.once('dialog', dialog => dialog.accept());
    await page.locator('#admin-characters button[type=submit]').click();
    await text('#admin-characters', '12345');
    await text('#admin-character-status', '0 awaiting a VO ID');
    assert.equal(await page.locator('#admin-characters input').count(), 0);
    page.once('dialog', dialog => dialog.dismiss());
    await page.locator('#admin-characters button', { hasText: 'Remove' }).click();
    await text('#admin-characters', '12345');
    page.once('dialog', dialog => dialog.accept());
    await page.locator('#admin-characters button', { hasText: 'Remove' }).click();
    await text('#admin-character-status', 'No registered characters');

    await page.setViewportSize({ width: 360, height: 800 });
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= window.innerWidth), true);
    await page.setViewportSize({ width: 1100, height: 860 });
    failAdminList = 503;
    await page.locator('#refresh-administration').click();
    await text('#admin-status', 'Accounts could not be loaded');
    assert.equal(await page.locator('#admin-accounts tr').count(), 0);
    assert.equal(await page.locator('#admin-account-list').isVisible(), false);
    failAdminList = 0;
    await page.locator('#refresh-administration').click();
    await visible(page.locator('#admin-account-list'));
    failAdminList = 403;
    await page.locator('#refresh-administration').click();
    await visible(page.locator('#account'));
    await text('#notice', 'administrator access is required');
    assert.equal(await page.locator('#nav-administration').isVisible(), false);
    assert.equal(await page.locator('#admin-accounts tr').count(), 0);
    failAdminList = 0;
    globalAdmin = 0;

    await page.locator('#nav-characters').click();
    await visible(page.locator('#characters'));
    await text('#character-status', 'No characters are linked yet');
    await page.locator('#nav-settings').click();
    await visible(page.locator('#settings'));
    await visible(page.locator('#settings-account'));
    assert.equal(await page.locator('#settings-character').isVisible(), false);
    await text('#settings-status', 'link a character');
    const publicChatSetting = page.locator('#setting-show_public_chat');
    const allianceChatSetting = page.locator('#setting-show_alliance_chat');
    const standingSetting = page.locator('#setting-show_target_standing');
    assert.equal(await publicChatSetting.isChecked(), true);
    await publicChatSetting.uncheck();
    await text('#notice', 'Public chat setting saved');
    assert.deepEqual(settingWrites.at(-1), { name: 'show_public_chat', value: 0 });
    assert.equal(await publicChatSetting.isChecked(), false);
    characters = [
      { id: 11, name: 'Miner', alliance_id: 5, alliance_name: 'ITO', alliance_role: 'administrator' },
      { id: 12, name: 'Trader', alliance_id: null, alliance_name: null, alliance_role: null },
      { id: 13, name: 'Explorer', alliance_id: null, alliance_name: null, alliance_role: null }
    ];
    await page.locator('#refresh-settings').click();
    await visible(page.locator('#settings-character'));
    await text('#settings-character-title', 'Miner (ID 11)');
    assert.equal(await publicChatSetting.isChecked(), false);
    assert.equal(await standingSetting.isChecked(), true);
    await standingSetting.uncheck();
    await text('#notice', 'Target standings setting saved');
    assert.deepEqual(settingWrites.at(-1), { character_id: '11', name: 'show_target_standing', value: 0 });
    assert.equal(await standingSetting.isChecked(), false);
    await page.locator('#character-select').selectOption('12');
    await text('#settings-character-title', 'Trader (ID 12)');
    await visible(page.locator('#settings-character'));
    assert.equal(await standingSetting.isChecked(), true);
    assert.equal(await publicChatSetting.isChecked(), false);
    await allianceChatSetting.uncheck();
    await text('#notice', 'Alliance chat setting saved');
    assert.deepEqual(settingWrites.at(-1), { name: 'show_alliance_chat', value: 0 });
    await page.locator('#character-select').selectOption('11');
    await text('#settings-character-title', 'Miner (ID 11)');
    assert.equal(await standingSetting.isChecked(), false);
    assert.equal(await allianceChatSetting.isChecked(), false);
    failSettingsWrite = true;
    await standingSetting.check();
    await text('#notice', 'Current settings have been reloaded');
    assert.equal(await standingSetting.isChecked(), false);
    failSettingsWrite = false;
    failSettingsRead = true;
    await page.locator('#refresh-settings').click();
    await text('#settings-status', 'Settings could not be loaded');
    assert.equal(await page.locator('#settings-account').isVisible(), false);
    assert.equal(await page.locator('#settings-character').isVisible(), false);
    failSettingsRead = false;
    await page.locator('#refresh-settings').click();
    await visible(page.locator('#settings-character'));
    assert.equal(await standingSetting.isChecked(), false);
    if (process.env.SKYNET_SETTINGS_SCREENSHOT) await page.screenshot({ path: process.env.SKYNET_SETTINGS_SCREENSHOT });
    await page.setViewportSize({ width: 375, height: 812 });
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);
    await page.setViewportSize({ width: 1100, height: 860 });
    // Faction data is rendered for every linked character, online or offline.
    characters[0].faction_id = 1;
    characters[0].guild_tag = 'ITO';
    characters[1].faction_id = 2;
    await page.locator('#nav-characters').click();
    await text('#character-name', 'Miner');
    await text('#character-alliance', 'ITO');
    await text('#character-role', 'Administrator');
    const characterRows = page.locator('#character-list .character-row');
    assert.equal(await characterRows.count(), 3);
    assert.equal(await characterRows.nth(0).locator('.character-name').textContent(), '[ITO] Miner');
    assert.equal(await characterRows.nth(0).locator('.faction-itani').evaluate(el => getComputedStyle(el).color), 'rgb(96, 128, 255)');
    assert.equal(await characterRows.nth(1).locator('.faction-serco').evaluate(el => getComputedStyle(el).color), 'rgb(255, 32, 32)');
    assert.equal(await characterRows.nth(2).locator('.character-faction').textContent(), 'Faction not yet reported');
    assert.equal(await characterRows.nth(0).getAttribute('data-selected'), 'true');
    await characterRows.nth(1).getByRole('button', {name: /Select Trader/}).click();
    assert.equal(await page.locator('#character-select').inputValue(), '12');
    assert.equal(await characterRows.count(), 3);
    assert.equal(await characterRows.nth(1).getAttribute('data-selected'), 'true');
    await text('#character-name', 'Trader');
    await text('#character-alliance', 'No alliance');
    delete characters[0].faction_id;
    delete characters[0].guild_tag;
    delete characters[1].faction_id;
    await page.locator('#nav-account').click();
    await visible(page.locator('#account'));
    await page.locator('#nav-characters').click();
    await text('#character-name', 'Trader');
    await page.locator('#nav-alliance').click();
    await visible(page.locator('#alliance'));
    await text('#alliance-character', 'Trader');
    await visible(page.locator('#alliance-create-form'));
    // Already-allied characters never show the creation form.
    await page.locator('#character-select').selectOption('11');
    await text('#alliance-name', 'ITO');
    assert.equal(await page.locator('#alliance-create-form').isVisible(), false);
    await visible(page.locator('#alliance-invite-section'));
    await fill('#alliance-find-form', { name: 'Explorer' });
    await page.locator('#alliance-find-form button[type=submit]').click();
    await text('#alliance-find-results', 'Explorer (ID 13)');
    await page.locator('#alliance-find-results button').click();
    await text('#notice', 'Invitation sent');
    await page.locator('#character-select').selectOption('13');
    await text('#invitation-list', 'Other Alliance');
    await page.locator('#invitation-list .alliance-row').filter({ hasText: 'Other Alliance' }).getByRole('button', { name: 'Decline' }).click();
    await text('#notice', 'Invitation declined');
    await text('#invitation-list', 'ITO');
    await page.locator('#invitation-list .alliance-row').filter({ hasText: 'ITO' }).getByRole('button', { name: 'Accept' }).click();
    await text('#notice', 'Alliance joined');
    await text('#alliance-role', 'Member');
    assert.equal(await page.locator('#alliance-invite-section').isVisible(), false);
    await visible(page.locator('#alliance-invitations'));
    await text('#invitation-status', 'No pending invitations');
    await text('#alliance-member-list', 'Miner');
    await visible(page.locator('#alliance-leave'));
    assert.equal(await page.locator('#alliance-member-list button').count(), 0);
    await text('#alliance-own-permission-list', 'View alliance asteroid data');
    await page.locator('#character-select').selectOption('11');
    const explorerRow = page.locator('#alliance-member-list .alliance-row').filter({ hasText: 'Explorer' });
    await explorerRow.getByRole('button', { name: 'Permissions' }).click();
    await visible(page.locator('#alliance-permission-editor'));
    const invitePermission = page.locator('#alliance-permission-list input[data-permission=invite]');
    assert.equal(await invitePermission.isChecked(), false);
    await invitePermission.check();
    await text('#notice', 'Invite other characters granted');
    assert.equal(await invitePermission.isChecked(), true);
    await invitePermission.uncheck();
    await text('#notice', 'Invite other characters revoked');
    assert.equal(await invitePermission.isChecked(), false);
    await page.locator('#alliance-permission-close').click();
    assert.equal(await page.locator('#alliance-permission-editor').isVisible(), false);
    await page.locator('#character-select').selectOption('13');
    await visible(page.locator('#alliance-own-permissions'));
    assert.equal(await page.locator('#alliance-permission-editor').isVisible(), false);
    page.once('dialog', dialog => dialog.dismiss());
    await page.locator('#alliance-leave').click();
    assert.equal(await page.locator('#alliance-name').textContent(), 'ITO');
    page.once('dialog', dialog => dialog.accept());
    await page.locator('#alliance-leave').click();
    await text('#notice', 'Alliance left');
    await text('#alliance-name', 'No alliance');
    // Rejoin and have the administrator remove the member.
    await page.locator('#character-select').selectOption('11');
    await visible(page.locator('#alliance-invite-section'));
    await fill('#alliance-find-form', { name: 'Explorer' });
    await page.locator('#alliance-find-form button[type=submit]').click();
    await page.locator('#alliance-find-results button').click();
    await text('#notice', 'Invitation sent');
    await page.locator('#character-select').selectOption('13');
    await page.locator('#invitation-list .alliance-row').filter({ hasText: 'ITO' }).getByRole('button', { name: 'Accept' }).click();
    await text('#notice', 'Alliance joined');
    await page.locator('#character-select').selectOption('11');
    await text('#alliance-member-list', 'Explorer');
    assert.equal(await page.locator('#alliance-leave').isVisible(), false);
    const transferButton = explorerRow.getByRole('button', { name: 'Transfer administration' });
    const beforeTransfer = writes;
    page.once('dialog', dialog => dialog.dismiss());
    await transferButton.click();
    assert.equal(writes, beforeTransfer, 'cancelled transfer sends no request');
    page.once('dialog', dialog => dialog.accept());
    await transferButton.click();
    await text('#notice', 'Administration transferred');
    await text('#alliance-role', 'Member');
    await visible(page.locator('#alliance-leave'));
    assert.equal(await page.locator('#alliance-member-list button').count(), 0);
    assert.equal(await page.locator('#alliance-permission-editor').isVisible(), false);
    await page.locator('#character-select').selectOption('13');
    await text('#alliance-role', 'Administrator');
    assert.equal(await page.locator('#alliance-leave').isVisible(), false);
    page.once('dialog', dialog => dialog.accept());
    await page.locator('#alliance-member-list .alliance-row').filter({ hasText: 'Miner' }).getByRole('button', { name: 'Transfer administration' }).click();
    await text('#notice', 'Administration transferred');
    await text('#alliance-role', 'Member');
    await page.locator('#character-select').selectOption('11');
    await text('#alliance-role', 'Administrator');
    page.once('dialog', dialog => dialog.accept());
    await page.locator('#alliance-member-list .alliance-row').filter({ hasText: 'Explorer' }).getByRole('button', { name: 'Remove' }).click();
    await text('#notice', 'Member removed');
    assert.equal(await page.locator('#alliance-member-list').textContent().then(text => text.includes('Explorer')), false);
    await page.locator('#character-select').selectOption('13');
    await text('#alliance-name', 'No alliance');
    assert.equal(await page.locator('#alliance-roster').isVisible(), false);
    await page.locator('#character-select').selectOption('12');
    await fill('#alliance-create-form', { name: 'ITO' });
    await page.locator('#alliance-create-form button[type=submit]').click();
    await text('#notice', 'already in use');
    await fill('#alliance-create-form', { name: 'Traders' });
    await page.locator('#alliance-create-form button[type=submit]').click();
    await text('#notice', 'Alliance created');
    await text('#alliance-name', 'Traders');
    await page.locator('#character-select').selectOption('11');
    await visible(page.locator('#alliance-invite-section'));
    await fill('#alliance-find-form', { name: 'Trader' });
    await page.locator('#alliance-find-form button[type=submit]').click();
    await text('#alliance-find-results', 'Trader (ID 12)');
    await page.locator('#alliance-find-results button').click();
    await text('#notice', 'Invitation sent');
    await page.locator('#character-select').selectOption('12');
    await text('#invitation-list', 'ITO');
    await text('#invitation-status', 'Leave your current alliance before accepting');
    assert.equal(await page.locator('#invitation-list').getByRole('button', { name: 'Accept' }).count(), 0);
    await page.locator('#invitation-list').getByRole('button', { name: 'Decline' }).click();
    await text('#notice', 'Invitation declined');
    await text('#invitation-status', 'No pending invitations');
    await text('#alliance-name', 'Traders');
    await text('#alliance-role', 'Administrator');
    assert.equal(await page.locator('#alliance-create-form').isVisible(), false);
    await page.locator('#nav-characters').click();
    await text('#character-alliance', 'Traders');
    await page.locator('#nav-alliance').click();
    await visible(page.locator('#alliance-disband-controls'));
    await fill('#alliance-contribution-form', { name: 'ITO' });
    page.once('dialog', dialog => dialog.accept());
    await page.locator('#alliance-contribution-form button[type=submit]').click();
    await text('#notice', 'Contribution offer sent');
    await text('#alliance-contribution-list', 'To ITO — pending');
    assert.equal(await page.locator('#alliance-contribution-list').getByRole('button', { name: 'Accept data' }).count(), 0);
    await page.locator('#character-select').selectOption('11');
    await text('#alliance-contribution-list', 'From Traders — pending');
    page.once('dialog', dialog => dialog.accept());
    await page.locator('#alliance-contribution-list').getByRole('button', { name: 'Accept data' }).click();
    await text('#notice', '3 new asteroid scans contributed');
    await page.locator('#character-select').selectOption('12');
    await text('#alliance-contribution-list', 'accepted (3 new scans copied)');
    const beforeDisband = writes;
    page.once('dialog', dialog => dialog.dismiss());
    await page.locator('#alliance-disband-discard').click();
    assert.equal(writes, beforeDisband, 'cancelled disband sends no request');
    page.once('dialog', dialog => dialog.accept());
    await page.locator('#alliance-disband-discard').click();
    await text('#notice', 'Alliance disbanded');
    await text('#alliance-name', 'No alliance');
    assert.equal(await page.locator('#alliance-contributions').isVisible(), false);
    await page.locator('#nav-account').click();
    await visible(page.locator('#account'));
    await text('#pending-email', valid.email);
    const beforeVerify = writes;
    await page.goto('about:blank');
    await page.goto(base + '/#verify=' + 'a'.repeat(64));
    await visible(page.locator('#verify'));
    assert.equal(writes, beforeVerify, 'opening link does not send a POST');
    assert.equal(new URL(page.url()).hash, '');
    await page.locator('#verify-confirm').click();
    await text('#notice', 'Email address verified');
    await text('#email-status', valid.email);
    await fill('#email-form', { email: 'replacement@example.org', web_password: valid.web_password });
    await page.locator('#email-form button[type=submit]').click();
    await text('#notice', 'Verification email requested');
    await text('#pending-email', 'replacement@example.org');
    await text('#email-status', valid.email);

    // Reload reads the session rather than saving account state in JS storage.
    await page.reload();
    await visible(page.locator('#account'));
    const change = { web_password: valid.web_password, game_username: 'NewPilot', game_password: 'next game password test' };
    failChange = true;
    await fill('#change-form', change);
    await page.locator('#change-form button[type=submit]').click();
    await text('#notice', 'could not be confirmed');
    await text('#game-name', 'GamePilot');
    failChange = false;
    await page.locator('#refresh').click();
    await fill('#change-form', change);
    await page.locator('#change-form button[type=submit]').click();
    await text('#notice', 'Game credentials updated');
    await text('#game-name', 'NewPilot');
    assert.equal(await page.locator('#change-form [name=web_password]').inputValue(), '');
    assert.equal(await page.locator('#change-form [name=game_password]').inputValue(), '');
    if (process.env.SKYNET_SCREENSHOT) await page.screenshot({ path: process.env.SKYNET_SCREENSHOT });
    failLogout = true;
    await page.locator('#logout').click();
    await text('#notice', 'Sign-out could not be confirmed');
    await visible(page.locator('#account'));
    failLogout = false;
    await page.locator('#logout').click();
    await text('#notice', 'Signed out');
    await visible(page.locator('#login'));
    assert.equal(await page.locator('#web-name').textContent(), '');
    assert.equal(await page.locator('#console-nav').isVisible(), false);
    assert.equal(await page.locator('#character-name').textContent(), '');
    assert.equal(await page.locator('#alliance-name').textContent(), '');
    assert.equal(await page.locator('#settings-account').isVisible(), false);
    assert.equal(await page.locator('#settings-character').isVisible(), false);
    assert.equal(await publicChatSetting.isChecked(), false);
    await page.locator('#show-forgot').click();
    await visible(page.locator('#forgot'));
    await fill('#forgot-form', { username: valid.web_username, email: valid.email });
    await page.locator('#forgot-form button[type=submit]').click();
    await text('#notice', 'If those details match a verified account');
    const beforeReset = writes;
    await page.goto('about:blank');
    await page.goto(base + '/#reset=' + 'b'.repeat(64));
    await visible(page.locator('#reset'));
    assert.equal(new URL(page.url()).hash, '');
    assert.equal(writes, beforeReset);
    await fill('#reset-form', { web_password: 'replacement website password', confirm_password: 'incorrect confirmation' });
    await page.locator('#reset-form button[type=submit]').click();
    await text('#notice', 'confirmation does not match');
    assert.equal(writes, beforeReset);
    await fill('#reset-form', { confirm_password: 'replacement website password' });
    await page.locator('#reset-form button[type=submit]').click();
    await text('#notice', 'Website password reset');
    await fill('#login-form', { username: valid.web_username, password: 'replacement website password' });
    await page.locator('#login-form button[type=submit]').click();
    await visible(page.locator('#account'));
    await text('#game-name', 'NewPilot');
    await page.locator('#logout').click();
    await text('#notice', 'Signed out');
    assert.deepEqual(await page.evaluate(() => [localStorage.length, sessionStorage.length]), [0, 0]);
    await page.setViewportSize({ width: 375, height: 812 });
    await page.locator('#show-register').click();
    await visible(page.locator('#register'));
    assert.equal(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), true);
    assert.deepEqual(errors, []);
    console.log('Account browser smoke test passed');
  } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
