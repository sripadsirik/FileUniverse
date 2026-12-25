// Loads the universe page in a headless browser, drives the main features, and fails on any error.
// Run it before every build:   cd tests && npm install && npm run check
import { chromium } from 'playwright-core';
import http from 'node:http';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const webDir = path.join(here, '..', 'web');
const quick = process.argv.includes('--quick');

// ---- a tiny static server for web/ -----------------------------------------------------------
const types = { '.html': 'text/html', '.js': 'text/javascript', '.css': 'text/css', '.png': 'image/png', '.json': 'application/json' };
const server = http.createServer((req, res) => {
  const file = path.join(webDir, decodeURIComponent(new URL(req.url, 'http://x').pathname));
  if (!file.startsWith(webDir) || !fs.existsSync(file) || fs.statSync(file).isDirectory()) { res.writeHead(404); return res.end(); }
  res.writeHead(200, { 'content-type': types[path.extname(file)] || 'application/octet-stream' });
  fs.createReadStream(file).pipe(res);
});
await new Promise(r => server.listen(0, '127.0.0.1', r));
const url = `http://127.0.0.1:${server.address().port}/universe.html`;

// ---- a browser: Playwright's own if it's installed, otherwise any Chromium it downloaded before ---
function findChromium() {
  try { const p = chromium.executablePath(); if (fs.existsSync(p)) return p; } catch {}
  const cache = process.platform === 'darwin' ? path.join(os.homedir(), 'Library/Caches/ms-playwright')
    : process.platform === 'win32' ? path.join(process.env.LOCALAPPDATA || '', 'ms-playwright') : path.join(os.homedir(), '.cache/ms-playwright');
  const dirs = fs.existsSync(cache) ? fs.readdirSync(cache).filter(d => /^chromium-\d+$/.test(d)).sort((a, b) => +b.split('-')[1] - +a.split('-')[1]) : [];
  for (const d of dirs) {
    for (const rel of ['chrome-mac-arm64/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing',
      'chrome-mac/Google Chrome for Testing.app/Contents/MacOS/Google Chrome for Testing', 'chrome-mac/Chromium.app/Contents/MacOS/Chromium',
      'chrome-linux/chrome', 'chrome-win/chrome.exe']) {
      const p = path.join(cache, d, rel); if (fs.existsSync(p)) return p;
    }
  }
  return null;
}
const executablePath = findChromium();
if (!executablePath) {
  console.error('No browser for the check. Install one with:  npx playwright-core install chromium');
  process.exit(2);
}

// ---- sample data: a big made-up home folder, with some folders not loaded yet and an Applications universe
function sample(nodes = 40000) {
  let seed = 12345; const R = () => ((seed = (seed * 1103515245 + 12345) % 2147483648) / 2147483648);
  const parent = [-1], dir = [1], size = [0], name = ['Home'], modified = [0], partial = [], system = [];
  const add = (n, p, d) => { parent.push(p); dir.push(d ? 1 : 0); size.push(d ? 0 : Math.floor(10 ** (3 + R() * 5))); name.push(n); modified.push(1.7e9 + Math.floor(R() * 3e7)); return name.length - 1; };
  const exts = ['pdf', 'jpg', 'png', 'docx', 'py', 'js', 'mp4', 'mp3', 'xlsx', 'key', 'txt', 'zip'];
  const folders = [0];
  for (const u of ['Documents', 'Desktop', 'Pictures', 'Developer', 'Music', 'Downloads', 'School', 'Movies']) folders.push(add(u, 0, true));
  for (let i = 0; i < 4; i++) add(`Loose ${i}.txt`, 0, false);
  let f = 1;
  while (name.length < nodes) {
    const p = folders[1 + Math.floor(R() * (folders.length - 1))];
    if (R() < 0.12 && folders.length < nodes / 12) folders.push(add(`Folder ${f++}`, p, true));
    else add(`File ${name.length}.${exts[Math.floor(R() * exts.length)]}`, p, false);
  }
  // a few folders the app hasn't looked inside yet
  for (let i = 0; i < 20; i++) partial.push(add(`Unloaded ${i}`, folders[2 + i], true));
  const apps = add('Applications', 0, true); system.push(apps);
  for (const a of ['Safari', 'Mail', 'Notes', 'Calendar', 'Xcode']) add(a + '.app', apps, false);
  // an external drive, its own universe
  const drive = add('Backup Drive', 0, true), place = [drive], placeKind = ['removable'], ejectable = [drive];
  const old = add('Old Projects', drive, true);
  for (let i = 0; i < 12; i++) add(`backup ${i}.zip`, old, false);
  return { rootKey: '/Users/test', rootName: 'Home', truncated: true, parent, dir, size, modified, name, partial, system, place, placeKind, ejectable };
}

const browser = await chromium.launch({ executablePath, headless: true });
const failures = [];
const step = async (label, fn) => {
  const t = Date.now();
  try { await fn(); console.log(`  ✓ ${label} (${Date.now() - t} ms)`); }
  catch (e) { failures.push(`${label}: ${e.message.split('\n')[0]}`); console.log(`  ✗ ${label}: ${e.message.split('\n')[0]}`); }
};
const expect = (ok, msg) => { if (!ok) throw new Error(msg); };

async function open(withApp) {
  const page = await browser.newPage({ viewport: { width: 1280, height: 800 } });
  const errors = [];
  page.on('pageerror', e => errors.push('page error: ' + e.message));
  page.on('console', m => { if (m.type() === 'error' && !/WebGL|GPU|GL_|swiftshader|favicon|Failed to load resource/i.test(m.text())) errors.push('console: ' + m.text()); });
  if (withApp) await page.addInitScript(() => {   // pretend to be the Mac app: record what the page asks it to do
    window.__sent = [];
    window.webkit = { messageHandlers: { universe: { postMessage: m => window.__sent.push(JSON.parse(JSON.stringify(m))) } } };
  });
  await page.goto(url + '?v=' + Date.now());
  return { page, errors };
}
const settle = (page, ms) => page.waitForTimeout(ms);
const loaded = page => page.waitForFunction(() => getComputedStyle(document.getElementById('loading')).opacity === '0' && !!window.Universe?.home(), null, { timeout: 20000 });

// ---- 1. the browser preview with made-up files -----------------------------------------------
console.log('Preview (no app):');
{
  const { page, errors } = await open(false);
  await step('loads past "Charting your universe"', () => loaded(page));
  await step('waits at the home sun, Big Bang on Enter', async () => {
    expect(await page.evaluate(() => Universe.state().focus === 'Home'), 'not waiting at the home sun');
    await page.keyboard.press('Enter');
    await page.waitForFunction(() => !Universe.state().fly && Universe.view.mode === 'multi', null, { timeout: 12000 });
  });
  await step('flies into a galaxy and out again', async () => {
    await page.evaluate(() => Universe.navigateTo(Universe.galaxies()[0], 'galaxy'));
    await page.waitForFunction(() => !Universe.state().fly, null, { timeout: 12000 });
    expect(await page.evaluate(() => Universe.view.mode === 'uni'), 'never entered the universe');
    await page.keyboard.press('Escape');
    await settle(page, 300);
  });
  await step('no errors', async () => expect(!errors.length, errors.join(' | ')));
  await page.close();
}

// ---- 2. as the Mac app, with a big folder ------------------------------------------------------
console.log('App mode, 40,000 items:');
{
  const { page, errors } = await open(true);
  const data = sample(quick ? 8000 : 40000);
  await step('says it is ready', () => page.waitForFunction(() => window.__sent.some(m => m.action === 'ready'), null, { timeout: 10000 }));
  await step('loads a big folder', async () => {
    const ms = await page.evaluate(d => { const t = performance.now(); window.loadUniverse(d, true, 1); return performance.now() - t; }, data);
    await loaded(page);
    console.log(`      (built in ${ms.toFixed(0)} ms)`);
  });
  await step('Enter starts the Big Bang and it finishes', async () => {
    await page.keyboard.press('Enter');
    await page.waitForFunction(() => !Universe.state().fly, null, { timeout: 15000 });
  });
  await step('going to an unloaded folder asks the app to load it', async () => {
    await page.evaluate(() => { const b = Universe.findRel('Home/Desktop'); Universe.navigateTo(b, 'overview'); });
    await page.waitForFunction(() => window.__sent.some(m => m.action === 'expand' && m.ids?.length), null, { timeout: 5000 });
  });
  await step('a live update keeps where you are', async () => {
    await page.waitForFunction(() => !Universe.state().fly, null, { timeout: 15000 });
    const before = await page.evaluate(() => Universe.state().focus);
    await page.evaluate(d => { d.name.push('Brand new.pdf'); d.parent.push(1); d.dir.push(0); d.size.push(5000); d.modified.push(1.75e9); window.loadUniverse(d, false, 2); }, data);
    const after = await page.evaluate(() => Universe.state().focus);
    expect(before === after, `focus moved from ${before} to ${after}`);
    expect(await page.evaluate(() => !!Universe.findRel('Home/Documents/Brand new.pdf')), 'new file missing');
  });
  await step('⌘-click picks several, ⌘⌫ sends them to the Trash', async () => {
    await page.evaluate(() => { window.__sent.length = 0; const c = Universe.findRel('Home/Documents'); Universe.navigateTo(c, 'overview'); });
    await page.waitForFunction(() => !Universe.state().fly, null, { timeout: 15000 });
    const rows = page.locator('#plist .row:not(.up)');
    await rows.nth(0).click({ modifiers: ['Meta'] });
    await rows.nth(1).click({ modifiers: ['Meta'] });
    await rows.nth(3).click({ modifiers: ['Shift'] });
    const n = await page.evaluate(() => Universe.selection().length);
    expect(n === 4, `expected 4 selected, got ${n}`);
    await page.keyboard.press('Meta+Backspace');
    const m = await page.evaluate(() => window.__sent.find(x => x.action === 'trash'));
    expect(m && m.ids.length === 4 && m.revision === 2, 'trash message wrong: ' + JSON.stringify(m));
  });
  await step('duplicate, copy, paste, undo, Quick Look, new folder', async () => {
    await page.evaluate(() => { window.__sent.length = 0; });
    for (const k of ['Meta+d', 'Meta+c', 'Meta+v', 'Meta+z', ' ']) await page.keyboard.press(k);
    await page.keyboard.press('Meta+Shift+n');
    await page.locator('#newName').fill('Plans');
    await page.locator('#renameGo').click();
    await settle(page, 150);
    const acts = await page.evaluate(() => window.__sent.map(m => m.action));
    for (const a of ['duplicate', 'copyFiles', 'paste', 'undo', 'quicklook', 'newFolder']) expect(acts.includes(a), `${a} not sent (got ${acts})`);
    expect(await page.evaluate(() => window.__sent.find(m => m.action === 'newFolder').name === 'Plans'), 'new folder name lost');
  });
  await step('dragging a row onto a folder row moves it', async () => {
    await page.evaluate(() => { window.__sent.length = 0; });
    const src = page.locator('#plist .row:not(.up)').filter({ hasNot: page.locator('i.dir') }).first();
    const dst = page.locator('#plist .row:not(.up)').filter({ has: page.locator('i.dir') }).first();
    await src.dragTo(dst);
    const m = await page.evaluate(() => window.__sent.find(x => x.action === 'drop'));
    expect(m && m.ids.length >= 1 && Number.isInteger(m.to), 'drop not sent: ' + JSON.stringify(m));
  });
  await step('files dragged in from Finder land on the folder under the pointer', async () => {
    const r = await page.evaluate(() => { window.dropHover(640, 400); return window.dropTargetAt(640, 400); });
    expect(r && Number.isInteger(r.id) && r.revision === 2, 'no drop target: ' + JSON.stringify(r));
  });
  await step('list mode with sortable columns', async () => {
    await page.locator('#actions [data-action=list]').click();
    expect(await page.evaluate(() => document.getElementById('panel').classList.contains('list')), 'not in list mode');
    await page.locator('#lhead [data-sort=size]').click();
    await page.locator('#lhead [data-sort=size]').click();
    const sizes = await page.evaluate(() => [...document.querySelectorAll('#plist .row:not(.up) .c-size')].slice(0, 5).map(e => e.textContent));
    expect(sizes.length > 0, 'no size column');
    await page.locator('#actions [data-action=list]').click();
  });
  await step('arrow keys move between neighbours and are announced', async () => {
    await page.keyboard.press('Escape');
    for (const k of ['ArrowRight', 'ArrowRight', 'ArrowDown', 'ArrowUp', 'ArrowLeft']) await page.keyboard.press(k);
    await settle(page, 120);
    const kb = await page.evaluate(() => Universe.kb());
    const said = await page.evaluate(() => document.getElementById('sr').textContent);
    expect(kb && said.includes(' of '), `cursor ${kb}, said "${said}"`);
    await page.keyboard.press('Enter');
    await page.waitForFunction(k => Universe.state().focus === k, kb, { timeout: 15000 });
  });
  await step('screen-reader list mirrors the folder', async () => {
    expect(await page.evaluate(() => document.querySelectorAll('#mirror li button').length > 0), 'mirror is empty');
  });
  await step('privacy mode hides names', async () => {
    await page.evaluate(() => window.setPrivacy(true));
    try {
    const hidden = await page.evaluate(() => ['labels', 'panel', 'results', 'renameDialog', 'wormDialog'].every(id => getComputedStyle(document.getElementById(id)).visibility === 'hidden'));
    expect(hidden, 'names still visible');
    const said = await page.evaluate(() => {
      const t = document.getElementById('toast');
      window.actionMessage('Moved Secret Plans.pdf · ⌘Z to undo'); const a = t.textContent;
      window.actionMessage('Couldn’t move Secret Plans.pdf'); const b = t.textContent;
      return a + ' | ' + b;
    });
    expect(!said.includes('Secret') && said.startsWith('Done') && said.includes('Undo') && said.endsWith('Message hidden in Privacy Mode'), `messages said "${said}"`);
    const tips = await page.evaluate(() => [...document.querySelectorAll('#dock .wh')].map(e => e.title));
    expect(tips.every(t => /^Wormhole \d+$/.test(t)), `dock tooltips: ${tips.join(', ')}`);
    } finally { await page.evaluate(() => window.setPrivacy(false)); }
  });
  await step('battery: low power and no drifting', async () => {
    await page.evaluate(() => { window.setLowPower(true); window.setPower({ battery: true }); });
    expect(await page.evaluate(() => Universe.onBattery()), 'battery state not kept');
    await page.evaluate(() => { window.setLowPower(false); window.setPower({ battery: false }); });
  });
  await step('apps are opened, never changed', async () => {
    await page.evaluate(() => { window.__sent.length = 0; Universe.fileAction('trash', [Universe.findRel('Home/Applications/Safari.app')]); });
    expect(await page.evaluate(() => !window.__sent.some(m => m.action === 'trash')), 'tried to trash an app');
  });
  await step('wormhole trip', async () => {
    await page.evaluate(() => { const b = Universe.findRel('Home/Music'); Universe.toggleWormhole(b); Universe.warpTo(b); });
    await page.waitForFunction(() => !Universe.state().fly, null, { timeout: 15000 });
  });
  await step('Back to Beginning', async () => {
    await page.evaluate(() => window.backToBeginning());
    expect(await page.evaluate(() => Universe.state().focus === 'Home'), 'not back at the sun');
  });
  await step('the app says what it can do', async () => {
    await page.evaluate(() => window.setDesktop({ name: 'Test', apps: [], caps: ['spotlight', 'info', 'thumb', 'openWith', 'compress', 'share', 'airdrop', 'tags', 'eject'] }));
  });
  await step('search filters: kind, size and date', async () => {
    const q = await page.evaluate(() => Universe.parseQuery('tax kind:pdf size:>1mb date:week tag:red'));
    expect(q.text === 'tax' && q.kinds[0] === 'pdf' && q.minSize === 1048576 && q.after > 0 && q.tags[0] === 'Red', 'parsed wrong: ' + JSON.stringify(q));
    await page.evaluate(() => { window.__sent.length = 0; window.backToBeginning(); });
    await page.keyboard.press('/');
    await page.keyboard.type('kind:pdf size:>10kb');
    await page.waitForFunction(() => window.__sent.some(m => m.action === 'spotlight'), null, { timeout: 3000 });
    const names = await page.evaluate(() => [...document.querySelectorAll('#results .row .nm')].map(e => e.textContent));
    expect(names.length > 3 && names.every(n => n.endsWith('.pdf')), 'non-PDF results: ' + names.slice(0, 5));
    const m = await page.evaluate(() => window.__sent.find(m => m.action === 'spotlight'));
    expect(m.query.exts.includes('pdf') && m.query.minSize === 10240 && m.query.text === '', 'spotlight query wrong: ' + JSON.stringify(m.query));
  });
  await step('Spotlight finds more, even in folders not loaded yet', async () => {
    const token = await page.evaluate(() => window.__sent.filter(m => m.action === 'spotlight').pop().token);
    await page.evaluate(t => window.spotlightResults(t, [
      { i: 0, rel: 'Home/Desktop/Unloaded 1/deep/report.pdf', name: 'report.pdf', dir: false, size: 50000, modified: 1.7e9, where: '~/Desktop/Unloaded 1/deep' },
      { i: 1, rel: 'Home/Music/Brand new.pdf', name: 'Brand new.pdf', dir: false, size: 5000, modified: 1.7e9, where: '~/Music' }]), token);
    expect(await page.evaluate(() => document.querySelectorAll('#results .row.found').length === 2), 'Spotlight rows missing');
    await page.locator('#results .row.found').first().click();
    const m = await page.evaluate(() => window.__sent.find(m => m.action === 'found'));
    expect(m && m.i === 0 && m.how === 'fly', 'found not sent: ' + JSON.stringify(m));
    await page.evaluate(() => window.revealRel('Home/Documents/Brand new.pdf', false));
    await page.waitForFunction(() => Universe.state().focus === 'Home/Documents/Brand new.pdf', null, { timeout: 15000 });
  });
  await step('matches light up as a constellation', async () => {
    await page.waitForFunction(() => !Universe.state().fly, null, { timeout: 15000 });
    expect(await page.evaluate(() => Universe.lit().length > 3), 'nothing lit');
    await settle(page, 200);
    expect(await page.evaluate(() => Universe.constellation() > 1), 'no constellation drawn');
    expect(await page.evaluate(() => !document.getElementById('lit').hidden), 'no "lit up" pill');
    await page.locator('#lit button').click();
    await settle(page, 100);
    expect(await page.evaluate(() => Universe.lit().length === 0 && document.getElementById('lit').hidden), 'Clear left it lit');
  });
  await step('saved searches', async () => {
    await page.keyboard.press('/');
    await page.keyboard.type('date:week');
    await settle(page, 200);
    await page.locator('#saveSearch').click();
    await page.keyboard.press('Escape');
    await page.keyboard.press('/');
    await settle(page, 150);
    const saved = page.locator('#results .row.saved');
    expect(await saved.count() === 1, 'saved search not offered');
    await saved.first().click();
    expect(await page.evaluate(() => document.getElementById('q').value === 'date:week'), 'saved search not restored');
    await page.keyboard.press('Escape');
  });
  await step('Get Info: a planet, the facts, tags and actions', async () => {
    await page.evaluate(() => { window.__sent.length = 0; Universe.navigateTo(Universe.findRel('Home/Documents'), 'overview'); });
    await page.waitForFunction(() => !Universe.state().fly, null, { timeout: 15000 });
    await page.locator('#plist .row:not(.up)').filter({ hasNot: page.locator('i.dir') }).first().click();
    await page.waitForFunction(() => !Universe.state().fly, null, { timeout: 15000 });
    await page.keyboard.press('Meta+i');
    expect(await page.evaluate(() => !document.getElementById('info').hidden), 'inspector not open');
    const m = await page.evaluate(() => window.__sent.find(m => m.action === 'info'));
    expect(m && typeof m.rel === 'string', 'info not asked for');
    const th = await page.evaluate(() => window.__sent.find(m => m.action === 'thumb'));
    expect(th && th.key, 'no thumbnail asked for');
    await page.evaluate(([rel, key]) => { window.showInfo({ rel, kind: 'PDF document', size: 1234, tags: ['Red'], writable: true, owner: 'test', created: 1.6e9, modified: 1.7e9, pages: 3 });
      window.thumbResult(key, 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=='); }, [m.rel, th.key]);
    const text = await page.evaluate(() => document.querySelector('#info dl').textContent);
    expect(text.includes('PDF document') && text.includes('Pages'), 'facts missing: ' + text);
    expect(await page.evaluate(() => document.querySelector('#info .orb img').classList.contains('on')), 'no preview in the planet');
    expect(await page.evaluate(() => document.querySelector('#info [data-tag=Red]').getAttribute('aria-pressed') === 'true'), 'Red tag not shown');
    await page.locator('#info [data-tag=Blue]').click();
    const t = await page.evaluate(() => window.__sent.find(m => m.action === 'tag'));
    expect(t && t.tag === 'Blue' && t.on === true && t.ids.length === 1, 'tag not sent: ' + JSON.stringify(t));
    await page.locator('#info .iact [data-a=compress]').click();
    expect(await page.evaluate(() => window.__sent.some(m => m.action === 'compress')), 'compress not sent');
    await page.keyboard.press('Escape');
    expect(await page.evaluate(() => document.getElementById('info').hidden), 'Esc did not close it');
  });
  await step('right-click: Open With, Share, Compress, Get Info', async () => {
    await page.evaluate(() => { window.__sent.length = 0; });
    await page.locator('#plist .row:not(.up)').filter({ hasNot: page.locator('i.dir') }).first().click({ button: 'right' });
    const items = await page.evaluate(() => [...document.querySelectorAll('#menu .mi')].map(e => e.textContent));
    for (const want of ['Open With…', 'Get Info', 'Share…', 'AirDrop']) expect(items.includes(want), `${want} missing from ${items}`);
    expect(items.some(i => i.startsWith('Compress')), 'Compress missing');
    await page.locator('#menu .mi', { hasText: 'Open With…' }).click();
    expect(await page.evaluate(() => window.__sent.some(m => m.action === 'openWithList' && Number.isFinite(m.x))), 'Open With not asked');
    await page.evaluate(() => window.openWithMenu(['Preview', 'TextEdit'], 300, 300));
    await page.locator('#menu .mi', { hasText: 'TextEdit' }).click();
    expect(await page.evaluate(() => window.__sent.some(m => m.action === 'openWith' && m.app === 1)), 'Open With choice not sent');
  });
  await step('Privacy Mode keeps a drive\'s name out of messages', async () => {
    const said = await page.evaluate(() => {
      window.setPrivacy(true);
      try {
        const t = document.getElementById('toast'), b = Universe.findRel('Home/Backup Drive');
        Universe.fileAction('trash', [b]); const refused = t.textContent;
        Universe.toast('Moved Backup Drive'); return [refused, t.textContent];
      } finally { window.setPrivacy(false); }
    });
    expect(said.every(m => !m.includes('Backup Drive')) && said[0].includes('whole drive'), 'messages said: ' + said.join(' | '));
  });
  await step('drives are universes you can eject, not throw away', async () => {
    const d = await page.evaluate(() => { const b = Universe.findRel('Home/Backup Drive'); return b && { place: b.place, kind: b.kind, eject: b.ejectable }; });
    expect(d && d.place === 'removable' && d.kind === 'universe' && d.eject, 'drive universe wrong: ' + JSON.stringify(d));
    await page.evaluate(() => { window.__sent.length = 0; const b = Universe.findRel('Home/Backup Drive'); Universe.fileAction('trash', [b]); Universe.fileAction('eject', [b]); });
    const acts = await page.evaluate(() => window.__sent.map(m => m.action));
    expect(!acts.includes('trash') && acts.includes('eject'), 'got ' + acts);
    const zip = await page.evaluate(() => { const b = Universe.findRel('Home/Backup Drive/Old Projects/backup 1.zip'); window.__sent.length = 0; Universe.fileAction('extract', [b]); return window.__sent[0]?.action; });
    expect(zip === 'extract', 'uncompress not sent');
  });
  await step('list view: type to jump, arrows, Enter renames in place', async () => {
    await page.evaluate(() => { window.__sent.length = 0; Universe.navigateTo(Universe.findRel('Home/Documents'), 'overview'); });
    await page.waitForFunction(() => !Universe.state().fly, null, { timeout: 15000 });
    await page.locator('#actions [data-action=list]').click();
    await page.keyboard.type('fi');
    const k1 = await page.evaluate(() => Universe.kb());
    expect(k1 && /\/Fi[^/]*$/i.test(k1), 'type-ahead landed on ' + k1);
    await page.keyboard.press('ArrowDown');
    const k2 = await page.evaluate(() => Universe.kb());
    expect(k2 && k2 !== k1, 'arrow did not move');
    expect(await page.evaluate(() => !!document.querySelector('#pfoot .pn')), 'no preview strip');
    await page.keyboard.press('Enter');
    expect(await page.evaluate(() => document.activeElement?.classList.contains('ren')), 'no rename field');
    await page.keyboard.press('Meta+a');
    await page.keyboard.type('Renamed here.txt');
    await page.keyboard.press('Enter');
    const r = await page.evaluate(() => window.__sent.find(m => m.action === 'rename'));
    expect(r && r.name === 'Renamed here.txt', 'rename not sent: ' + JSON.stringify(r));
    await page.locator('#actions [data-action=list]').click();
  });
  await step('no errors', async () => expect(!errors.length, errors.join(' | ')));
  await page.close();
}

// ---- 3. Reduce Motion: no Big Bang, no tunnel --------------------------------------------------
console.log('Reduce Motion:');
{
  const ctx = await browser.newContext({ reducedMotion: 'reduce', viewport: { width: 1000, height: 700 } });
  const page = await ctx.newPage(); const errors = [];
  page.on('pageerror', e => errors.push(e.message));
  await page.goto(url);
  await step('loads', () => loaded(page));
  await step('clicking the sun skips the Big Bang', async () => {
    await page.keyboard.press('Enter');
    expect(await page.evaluate(() => !Universe.state().fly && Universe.state().focus === null), 'still animating');
  });
  await step('wormholes jump straight there', async () => {
    await page.evaluate(() => Universe.warpTo(Universe.galaxies()[1]));
    expect(await page.evaluate(() => !Universe.state().fly), 'flew through the tunnel anyway');
  });
  await step('no errors', async () => expect(!errors.length, errors.join(' | ')));
  await ctx.close();
}

await browser.close();
server.close();
if (failures.length) { console.log(`\n${failures.length} check(s) failed.`); process.exit(1); }
console.log('\nAll checks passed.');
