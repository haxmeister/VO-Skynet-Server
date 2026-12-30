// Test the actual settings and administration JavaScript with a small DOM and API stand-in.
// No browser binary or npm packages are needed. test-web-pages.cjs tests
// the full rendered website with Playwright when a browser is available.
'use strict';
const { execFileSync } = require('node:child_process');
const assert = require('node:assert/strict');
const vm = require('node:vm');

function asset(path) {
  return execFileSync('perl', ['-Ilib', '-MSkynet::Web::Pages', '-e',
    'print Skynet::Web::Pages::asset($ARGV[0])->[1]', path], { encoding: 'utf8' });
}

class Element {
  constructor(tag, attributes = '') {
    this.tag = tag;
    this.hidden = /\bhidden\b/.test(attributes);
    this.disabled = /\bdisabled\b/.test(attributes);
    this.checked = false;
    this.textContent = '';
    this.value = '';
    this.children = [];
    this.dataset = {};
    this.attributes = {};
    this.handlers = {};
    this.elements = new Proxy({}, {
      get: (all, name) => all[name] ??= { value: '' }
    });
  }
  addEventListener(name, cb) { this.handlers[name] = cb; }
  fire(name) { assert.ok(this.handlers[name], 'missing ' + name + ' handler'); this.handlers[name]({ preventDefault() {} }); }
  append(...nodes) { this.children.push(...nodes); }
  replaceChildren(...nodes) { this.children = nodes; }
  setAttribute(name, value) { this.attributes[name] = value; }
  removeAttribute(name) { delete this.attributes[name]; }
  reset() {}
  focus() {}
}

// Parse the actual HTML's IDs so missing elements in the web page fail.
const elements = new Map();
for (const match of asset('/').matchAll(/<([a-z][\w-]*)\b([^>]*?\bid="([^"]+)"[^>]*)>/gi)) {
  assert.ok(!elements.has(match[3]), 'duplicate HTML id: ' + match[3]);
  elements.set(match[3], new Element(match[1], match[2]));
}
const get = id => {
  assert.ok(elements.has(id), 'missing page element: ' + id);
  return elements.get(id);
};
const document = {
  getElementById: get,
  createElement: tag => new Element(tag),
  createTextNode: text => ({ textContent: text }),
  querySelectorAll: selector => selector === 'input[type="password"]' ? []
    : [...elements.values()].filter(el => ['button', 'input', 'select'].includes(el.tag))
};
let loggedIn = true, characters = [], readFailure, writeFailure, delayWrite;
let malformedRead = false;
let accountRole = 0, adminFailure, malformedAdmin = false, delayAdminRead, logoutFailure;
let adminRequests = 0, confirmLink = true, linkFailure;
const adminCharacters = [
  { id: 11, player_id: 7, name: 'Miner', vo_character_id: null, retired_at: null },
  { id: 12, player_id: 8, name: 'Miner', vo_character_id: 54321, retired_at: 1798500000 }
];
const linkWrites = [];
const removalWrites = [];
let removalFailure;
const adminRows = [
  { player_id: 7, web_username: 'WebPilot', game_username: 'GamePilot', is_admin: 1 },
  { player_id: 8, web_username: '<Test & User>', game_username: 'OtherPilot', is_admin: 0 },
  { player_id: 9, web_username: null, game_username: 'DevPilot', is_admin: 0 }
];
const account = { show_public_chat: 1, show_alliance_chat: 1 };
const perCharacter = new Map();
const writes = [];
const reads = [];
const reply = (status, result = {}, error) => ({
  status, ok: status < 400, json: async () => structuredClone({ ok: status < 400 ? 1 : 0, result, error })
});
async function fetch(path, options) {
  assert.equal(options.credentials, 'same-origin');
  assert.equal(options.cache, 'no-store');
  if (!loggedIn) return reply(401, {}, 'Website login required');
  if (path === '/api/account') return reply(200, {
    player_id: 7, web_username: 'WebPilot', game_username: 'GamePilot', is_admin: accountRole
  });
  if (path === '/api/account/characters') return reply(200, { characters });
  if (path === '/api/admin/accounts') {
    assert.equal(options.method, undefined);
    assert.equal(options.body, undefined);
    adminRequests++;
    if (delayAdminRead) await delayAdminRead;
    if (adminFailure) return reply(adminFailure);
    if (accountRole !== 1) return reply(403);
    return reply(200, { accounts: malformedAdmin ? [{ player_id: 7, is_admin: 1 }] : adminRows, characters: adminCharacters });
  }
  if (path === '/api/account/logout') {
    if (logoutFailure) return reply(logoutFailure);
    loggedIn = false;
    return reply(200);
  }
  assert.equal(options.method, 'POST');
  assert.equal(options.headers['X-Skynet-CSRF'], '1');
  assert.equal(options.headers['Content-Type'], 'application/json');
  const fields = JSON.parse(options.body);
  assert.ok(!('player_id' in fields), 'browser never supplies the owner ID');
  if (path === '/api/admin/character-link') {
    linkWrites.push(fields);
    assert.deepEqual(Object.keys(fields).sort(), ['character_id', 'vo_character_id']);
    if (linkFailure) return reply(linkFailure, {}, linkFailure === 409 ? 'VO character ID already linked' : undefined);
    if (accountRole !== 1) return reply(403);
    const character = adminCharacters.find(row => String(row.id) === fields.character_id);
    assert.ok(character && character.vo_character_id === null);
    character.vo_character_id = Number(fields.vo_character_id);
    return reply(200);
  }
  if (path === '/api/admin/character-remove') {
    removalWrites.push([path, fields]);
    assert.deepEqual(Object.keys(fields), ['character_id']);
    if (removalFailure) return reply(409, {}, removalFailure);
    if (accountRole !== 1) return reply(403);
    const index = adminCharacters.findIndex(row => String(row.id) === fields.character_id);
    assert.ok(index >= 0);
    adminCharacters.splice(index, 1);
    return reply(200);
  }
  if (path === '/api/settings/get') {
    reads.push(fields);
    if (readFailure) return reply(readFailure);
    const character = characters.find(entry => String(entry.id) === fields.character_id);
    if (fields.character_id && !character) return reply(404);
    return reply(200, {
      account: malformedRead ? { show_public_chat: '0' } : account,
      character_id: character?.id ?? null,
      character: character ? { show_target_standing: perCharacter.get(character.id) ?? 1 } : null
    });
  }
  if (path === '/api/settings/set') {
    writes.push(fields);
    if (delayWrite) await delayWrite;
    if (writeFailure && writeFailure !== 'after_commit') return reply(writeFailure);
    if (fields.name === 'show_target_standing') {
      const character = characters.find(entry => String(entry.id) === fields.character_id);
      if (!character) return reply(404);
      assert.deepEqual(Object.keys(fields).sort(), ['character_id', 'name', 'value']);
      perCharacter.set(character.id, fields.value);
    } else {
      assert.ok(Object.hasOwn(account, fields.name));
      assert.deepEqual(Object.keys(fields).sort(), ['name', 'value']);
      account[fields.name] = fields.value;
    }
    return reply(writeFailure === 'after_commit' ? 503 : 200);
  }
  throw new Error('Unexpected API path: ' + path);
}

const context = vm.createContext({
  document, fetch, AbortController, setTimeout, clearTimeout,
  window: { location: { hash: '' }, addEventListener() {}, confirm() { return confirmLink; } }
});
vm.runInContext(asset('/assets/account.js'), context);
async function idle() {
  for (let i = 0; i < 100; i++) {
    if (!vm.runInContext('busy', context)) return;
    await new Promise(resolve => setImmediate(resolve));
  }
  throw new Error('Page stayed busy');
}
async function fire(id, event = 'click') {
  get(id).fire(event);
  await idle();
}
async function selectCharacter(id) {
  get('character-select').value = id;
  await fire('character-select', 'change');
}
async function change(name, value) {
  get('setting-' + name).checked = value;
  await fire('setting-' + name, 'change');
}
const checked = name => get('setting-' + name).checked;
const hidden = id => get(id).hidden;
const status = () => get('settings-status').textContent;
const notice = () => get('notice').textContent;

(async () => {
  await idle();
  assert.ok(!hidden('account'));
  await fire('nav-settings');
  assert.ok(!hidden('settings') && !hidden('settings-account') && hidden('settings-character'));
  assert.equal(get('nav-settings').attributes['aria-current'], 'page');
  assert.match(status(), /link a character/);
  assert.deepEqual(reads.at(-1), {});
  assert.equal(writes.length, 0);
  assert.equal(checked('show_public_chat'), true);
  await change('show_public_chat', false);
  assert.deepEqual(writes.at(-1), { name: 'show_public_chat', value: 0 });
  assert.equal(checked('show_public_chat'), false);
  assert.match(notice(), /saved/);

  characters = [{ id: 11, name: 'Miner' }, { id: 12, name: 'Trader' }];
  await fire('refresh-settings');
  assert.equal(get('settings-character-title').textContent, 'Character settings: Miner (ID 11)');
  assert.ok(!hidden('settings-character'));
  assert.equal(checked('show_public_chat'), false);
  assert.equal(checked('show_target_standing'), true);
  await change('show_target_standing', false);
  assert.deepEqual(writes.at(-1), { character_id: '11', name: 'show_target_standing', value: 0 });
  await selectCharacter('12');
  assert.equal(checked('show_target_standing'), true);
  assert.equal(checked('show_public_chat'), false);
  await change('show_alliance_chat', false);
  assert.deepEqual(writes.at(-1), { name: 'show_alliance_chat', value: 0 });
  await selectCharacter('11');
  assert.equal(checked('show_target_standing'), false);
  assert.equal(checked('show_alliance_chat'), false);

  // An unconfirmed write may have been rejected or committed; use the
  // fresh server snapshot rather than keeping an optimistic checkbox.
  writeFailure = 503;
  await change('show_target_standing', true);
  assert.equal(checked('show_target_standing'), false);
  assert.match(notice(), /could not be confirmed.*reloaded/);
  writeFailure = 'after_commit';
  await change('show_target_standing', true);
  assert.equal(checked('show_target_standing'), true);
  assert.match(notice(), /could not be confirmed.*reloaded/);
  writeFailure = undefined;

  // While saving, both the selector and all other controls stay disabled.
  let finishWrite;
  delayWrite = new Promise(resolve => { finishWrite = resolve; });
  get('setting-show_target_standing').checked = false;
  get('setting-show_target_standing').fire('change');
  assert.equal(get('character-select').disabled, true);
  assert.equal(get('setting-show_public_chat').disabled, true);
  const before = writes.length;
  get('setting-show_public_chat').fire('change');
  assert.equal(writes.length, before);
  finishWrite();
  delayWrite = undefined;
  await idle();
  assert.equal(get('character-select').disabled, false);
  assert.equal(checked('show_target_standing'), false);

  readFailure = 503;
  await fire('refresh-settings');
  assert.ok(hidden('settings-account') && hidden('settings-character'));
  assert.equal(get('settings-account').disabled, true);
  assert.match(status(), /could not be loaded/);
  readFailure = undefined;
  malformedRead = true;
  await fire('refresh-settings');
  assert.ok(hidden('settings-account') && hidden('settings-character'));
  malformedRead = false;
  await fire('refresh-settings');
  assert.ok(!hidden('settings-character'));
  assert.equal(checked('show_public_chat'), false);

  // If the selected character disappears, keep account settings usable.
  characters.shift();
  await change('show_target_standing', true);
  assert.ok(!hidden('settings-account') && hidden('settings-character'));
  assert.match(status(), /character is no longer available/);
  assert.deepEqual(reads.at(-1), {});
  await change('show_public_chat', true);
  assert.deepEqual(writes.at(-1), { name: 'show_public_chat', value: 1 });
  await fire('refresh-settings');
  assert.match(get('settings-character-title').textContent, /Trader/);

  writeFailure = 429;
  await change('show_target_standing', false);
  assert.ok(hidden('settings-account') && hidden('settings-character'));
  assert.match(notice(), /Too many requests/);
  writeFailure = undefined;
  await fire('refresh-settings');
  assert.ok(!hidden('settings-character'));
  loggedIn = false;
  await change('show_target_standing', false);
  assert.ok(!hidden('login') && hidden('settings-account') && hidden('settings-character'));
  assert.equal(checked('show_public_chat'), false);
  assert.match(notice(), /session has ended/);
  // Use the actual page renderer with the live VO colors. No inline styles
  // or HTML interpolation are needed, and the guild tag is optional.
  const colored = vm.runInContext("characterLabel({ name: '<Pilot>', faction_id: 1, guild_tag: 'ITO' }, 'Target: ', ': ALLY')", context);
  assert.equal(colored.children[0].textContent, 'Target: ');
  assert.equal(colored.children[1].className, 'faction-itani');
  assert.equal(colored.children[1].textContent, '[ITO] <Pilot>');
  assert.equal(colored.children[2].textContent, ': ALLY');
  const serco = vm.runInContext("characterLabel({ name: 'Enemy', faction_id: 2, guild_tag: '' })", context);
  assert.equal(serco.children[1].className, 'faction-serco');
  assert.equal(serco.children[1].textContent, 'Enemy');
  const uit = vm.runInContext("characterLabel({ name: 'Trader', faction_id: 3, guild_tag: 'ITO' })", context);
  assert.equal(uit.children[1].className, 'faction-uit');
  assert.equal(uit.children[1].textContent, '[ITO] Trader');
  const unknown = vm.runInContext("characterLabel({ name: '<Unknown>', faction_id: 'style injection', guild_tag: 'BAD[ ]' })", context);
  assert.equal(unknown.textContent, '<Unknown>');
  assert.match(asset('/assets/account.css'), /\.faction-itani \{ color: #6080FF; \}/);
  assert.match(asset('/assets/account.css'), /\.faction-serco \{ color: #FF2020; \}/);
  assert.match(asset('/assets/account.css'), /\.faction-uit \{ color: #C0C000; \}/);
  // A colored account selector uses only a fixed class and text content.
  vm.runInContext("setCharacters([{id: 42, name: 'Colored Pilot', faction_id: 3, guild_tag: 'ITO', alliance_name: 'Test Alliance', alliance_role: 'member'}, {id: 43, name: 'Another Pilot', faction_id: 2}, {id: 44, name: 'Unknown Faction'}])", context);
  assert.equal(get('character-name').children[1].textContent, '[ITO] Colored Pilot');
  assert.equal(get('character-select').className, 'faction-uit');
  assert.equal(get('character-select').children[0].className, 'faction-uit');
  assert.match(get('character-select').children[0].textContent, /^\[ITO\] Colored Pilot/);
  const linked = () => get('character-list').children;
  assert.equal(linked().length, 3, 'all linked characters appear, not only selected one');
  assert.equal(get('character-list').hidden, false);
  assert.equal(linked()[0].children[0].children[0].children[1].textContent, '[ITO] Colored Pilot');
  assert.equal(linked()[0].children[0].children[0].children[1].className, 'faction-uit');
  assert.equal(linked()[1].children[0].children[0].children[1].className, 'faction-serco');
  assert.equal(linked()[2].children[0].children[1].textContent, 'Faction not yet reported');
  assert.equal(linked()[0].dataset.selected, 'true');
  const oldWriteCount = writes.length;
  // Switch via roster, not the drop-down. No game session or settings write.
  vm.runInContext("show('characters')", context);
  linked()[1].children[1].fire('click');
  assert.equal(get('character-select').value, '43');
  assert.equal(linked()[1].dataset.selected, 'true');
  assert.equal(linked()[0].dataset.selected, 'false');
  assert.equal(get('character-name').children[1].textContent, 'Another Pilot');
  assert.equal(writes.length, oldWriteCount);
  assert.equal(linked().length, 3);
  vm.runInContext("setCharacters([])", context);
  assert.equal(get('character-list').hidden, true);
  assert.equal(linked().length, 0);
  assert.equal(get('character-select').className, '');
  console.log('VO faction and guild appearance: native palette, safe text and missing-data fallback passed');
  console.log('Settings page: scoped saves, character switching, refresh, failures and session cleanup passed');

  // Start another account read, as at sign-in. All prior session data is gone.
  loggedIn = true;
  await vm.runInContext('run(() => readAccount())', context);
  assert.ok(!hidden('account') && hidden('nav-administration'));
  await fire('nav-administration'); // even a forced click must not request the list
  assert.ok(hidden('administration') && !hidden('account'));
  assert.equal(adminRequests, 0);
  accountRole = '1'; // invalid role type must fail closed
  await fire('refresh');
  assert.ok(hidden('nav-administration'));

  accountRole = 1;
  await fire('refresh');
  assert.ok(!hidden('nav-administration'));
  await fire('nav-administration');
  assert.ok(!hidden('administration') && !hidden('admin-account-list') && hidden('character-context'));
  assert.equal(get('nav-administration').attributes['aria-current'], 'page');
  assert.equal(get('admin-status').textContent, '3 registered accounts');
  const rows = () => get('admin-accounts').children.map(row => row.children.map(cell => cell.textContent));
  assert.deepEqual(rows(), [
    ['7', 'WebPilot', 'GamePilot', 'Administrator'],
    ['8', '<Test & User>', 'OtherPilot', 'Player'],
    ['9', 'Not linked', 'DevPilot', 'Player']
  ]);
  assert.equal(get('admin-accounts').children[0].children[3].className, 'admin-role');
  assert.ok(!hidden('admin-character-section') && !hidden('admin-character-list'));
  const charRows = () => get('admin-characters').children;
  assert.equal(charRows().length, 2);
  assert.equal(charRows()[1].children[2].textContent, '54321');
  assert.match(get('admin-character-status').textContent, /1 awaiting a VO ID/);
  async function submitLink(value) {
    const form = charRows()[0].children[2].children[0];
    form.children[0].value = value;
    form.fire('submit');
    await idle();
  }
  await submitLink('0');
  assert.equal(linkWrites.length, 0, 'invalid VO ID not sent');
  confirmLink = false;
  await submitLink('12345');
  assert.equal(linkWrites.length, 0, 'cancelled link not sent');
  confirmLink = true;
  linkFailure = 409;
  await submitLink('54321');
  assert.match(notice(), /already linked/);
  assert.equal(adminCharacters[0].vo_character_id, null);
  linkFailure = undefined;
  await submitLink('12345');
  assert.deepEqual(linkWrites.at(-1), { character_id: '11', vo_character_id: '12345' });
  assert.equal(charRows()[0].children[2].textContent, '12345');
  assert.equal(charRows()[0].children[2].children.length, 0, 'linked ID no longer editable');
  assert.match(get('admin-character-status').textContent, /0 awaiting a VO ID/);
  assert.match(notice(), /link saved/);
  assert.equal(charRows()[0].children[3].textContent, 'Active');
  const removeButton = () => charRows()[0].children[4].children[0];
  assert.equal(removeButton().textContent, 'Remove');
  assert.equal(charRows()[1].children[3].textContent, 'Previously retired');
  assert.equal(charRows()[1].children[4].children[0].textContent, 'Remove');
  confirmLink = false;
  removeButton().fire('click');
  await idle();
  assert.equal(removalWrites.length, 0, 'cancelled removal not sent');
  confirmLink = true;
  removalFailure = 'Transfer alliance administration before removal';
  removeButton().fire('click');
  await idle();
  assert.match(notice(), /Transfer alliance administration/);
  assert.equal(charRows()[0].children[3].textContent, 'Active');
  removalFailure = undefined;
  removeButton().fire('click');
  await idle();
  assert.deepEqual(removalWrites.at(-1), ['/api/admin/character-remove', { character_id: '11' }]);
  assert.equal(charRows().length, 1, 'removed record no longer listed');
  assert.equal(charRows()[0].children[2].textContent, '54321');
  assert.match(notice(), /Character removed/);
  removeButton().fire('click');
  await idle();
  assert.deepEqual(removalWrites.at(-1), ['/api/admin/character-remove', { character_id: '12' }]);
  assert.equal(charRows().length, 0, 'previously retired record can be removed');
  assert.match(get('admin-character-status').textContent, /No registered characters/);

  await fire('nav-account');
  assert.ok(hidden('administration') && !hidden('character-context'));
  assert.deepEqual(rows(), []);
  assert.deepEqual(charRows(), []);
  await fire('nav-administration');
  adminFailure = 503;
  await fire('refresh-administration');
  assert.ok(!hidden('administration') && hidden('admin-account-list'));
  assert.deepEqual(rows(), []);
  assert.match(get('admin-status').textContent, /could not be loaded/);
  adminFailure = 429;
  await fire('refresh-administration');
  assert.match(get('admin-status').textContent, /Too many requests/);
  adminFailure = undefined;
  malformedAdmin = true;
  await fire('refresh-administration');
  assert.ok(hidden('admin-account-list'));
  assert.deepEqual(rows(), []);
  malformedAdmin = false;
  await fire('refresh-administration');
  assert.equal(rows().length, 3);
  let releaseRead;
  delayAdminRead = new Promise(resolve => { releaseRead = resolve; });
  get('refresh-administration').fire('click');
  assert.ok(hidden('admin-account-list'));
  assert.deepEqual(rows(), []);
  assert.ok(get('refresh-administration').disabled, 'refresh disabled while the list is loading');
  releaseRead();
  await idle();
  delayAdminRead = undefined;
  assert.equal(rows().length, 3);

  accountRole = 0;
  const beforeRevoke = adminRequests;
  await fire('refresh-administration');
  assert.ok(!hidden('account') && hidden('nav-administration') && hidden('administration'));
  assert.deepEqual(rows(), []);
  assert.equal(adminRequests, beforeRevoke);
  assert.match(notice(), /administrator access is required/);

  accountRole = 1;
  await fire('refresh');
  await fire('nav-administration');
  adminFailure = 403; // privilege revoked after account details were read
  await fire('refresh-administration');
  assert.ok(!hidden('account') && hidden('nav-administration') && hidden('administration'));
  assert.deepEqual(rows(), []);
  assert.match(notice(), /administrator access is required/);

  adminFailure = undefined;
  await fire('refresh');
  await fire('nav-administration');
  assert.equal(rows().length, 3);
  adminFailure = 401;
  await fire('refresh-administration');
  assert.ok(!hidden('login') && hidden('nav-administration') && hidden('administration'));
  assert.deepEqual(rows(), []);
  assert.match(notice(), /session has ended/);

  adminFailure = undefined;
  await vm.runInContext('run(() => readAccount())', context);
  await fire('nav-administration');
  logoutFailure = 503;
  await fire('logout');
  assert.ok(!hidden('administration') && hidden('admin-account-list'));
  assert.deepEqual(rows(), []);
  assert.match(notice(), /Sign-out could not be confirmed/);
  logoutFailure = undefined;
  await fire('refresh-administration');
  assert.equal(rows().length, 3);
  await fire('logout');
  assert.ok(!hidden('login') && hidden('nav-administration') && hidden('administration'));
  assert.deepEqual(rows(), []);
  console.log('Administration page: role gating, account list, read failures, revocation, expiration and logout passed');
})().catch(error => { console.error(error); process.exitCode = 1; });
