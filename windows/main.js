// File Universe for Windows: a live wallpaper that turns your files into a multiverse.
// A borderless window sits at the very back (above the desktop icons, below every app) and shows the universe.
const { app, BrowserWindow, Tray, Menu, nativeImage, shell, clipboard, dialog, ipcMain, screen, powerMonitor } = require('electron');
const path = require('path');
const fs = require('fs');
const os = require('os');
const { FileTree } = require('./scan');

if (!app.requestSingleInstanceLock()) { app.quit(); process.exit(0); }

const settingsFile = path.join(app.getPath('userData'), 'settings.json');
const settings = { root: os.homedir(), lowPower: false, autoBattery: true, privacy: false, showHidden: false, showAppData: false, openBuildFolders: false, appsUniverse: true };
try { Object.assign(settings, JSON.parse(fs.readFileSync(settingsFile, 'utf8'))); } catch {}
const save = () => { try { fs.mkdirSync(path.dirname(settingsFile), { recursive: true }); fs.writeFileSync(settingsFile, JSON.stringify(settings, null, 2)); } catch {} };

let win = null, tray = null;
let tree = null, watcher = null, latest = null, pushedJSON = null, pushedShape = null, pageReady = false, resetNext = false, manualRefresh = false;
let revision = 0, pushTimer = null, lastPush = 0, minGap = 4000;
const revisionNodes = new Map();
const applications = new Map();

function run(js) { if (win && !win.isDestroyed()) win.webContents.executeJavaScript(js).catch(e => console.log('page error:', e.message)); }
function report(message) { run('window.actionMessage(' + JSON.stringify(message) + ')'); }

// ---- keep the window behind every other window -------------------------------------------
let SetWindowPos = null, moveFile = null;
if (process.platform === 'win32') {
  try {
    const koffi = require('koffi');
    moveFile = koffi.load('kernel32.dll').func('int __stdcall MoveFileExW(str16, str16, uint32_t)');
    const user32 = koffi.load('user32.dll');
    SetWindowPos = user32.func('bool __stdcall SetWindowPos(intptr_t hWnd, intptr_t after, int X, int Y, int cx, int cy, uint32_t flags)');
  } catch (e) { console.log('Could not load user32:', e.message); }
}
function sendToBack() {
  if (!SetWindowPos || !win || win.isDestroyed()) return;
  try {
    const buf = win.getNativeWindowHandle();
    const hwnd = buf.length >= 8 ? Number(buf.readBigUInt64LE(0)) : buf.readUInt32LE(0);
    SetWindowPos(hwnd, 1 /* HWND_BOTTOM */, 0, 0, 0, 0, 0x0001 | 0x0002 | 0x0010 /* NOSIZE | NOMOVE | NOACTIVATE */);
  } catch (e) { console.log('SetWindowPos failed:', e.message); }
}
function fitToScreen() { if (win) win.setBounds(screen.getPrimaryDisplay().bounds); }

function createWindow() {
  const { bounds } = screen.getPrimaryDisplay();
  win = new BrowserWindow({
    ...bounds, frame: false, resizable: false, movable: false, minimizable: false, maximizable: false, fullscreenable: false,
    skipTaskbar: true, focusable: true, show: false, hasShadow: false, backgroundColor: '#000000', title: 'File Universe',
    webPreferences: { preload: path.join(__dirname, 'preload.js'), contextIsolation: true, sandbox: false, backgroundThrottling: false },
  });
  win.setMenu(null);
  win.loadFile(path.join(app.isPackaged ? process.resourcesPath : path.dirname(__dirname), 'web', 'universe.html'));
  win.once('ready-to-show', () => { win.showInactive(); sendToBack(); });
  for (const ev of ['focus', 'show', 'restore']) win.on(ev, sendToBack);   // clicking it must never bring it in front of your apps
  win.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
  win.webContents.on('will-navigate', e => e.preventDefault());
  win.webContents.on('render-process-gone', () => { pageReady = false; pushedJSON = null; win.reload(); });   // bring it back if the page ever crashes
}

// ---- your files: scanned once, then kept up to date as they change -------------------------
function sendDesktop() {
  const apps = Array.from(applications, ([key, file]) => ({ key, name: path.basename(file, '.lnk') }));
  const config = { apps, wormStyles: settings.wormStyles, name: os.userInfo().username, clock: settings.clock !== false };
  run('window.setDesktop(' + JSON.stringify(config) + ')');
}
async function loadAppList() {
  applications.clear();
  const visit = async folder => {
    for (const e of await fs.promises.readdir(folder, { withFileTypes: true }).catch(() => [])) {
      const file = path.join(folder, e.name);
      if (e.isDirectory() && !e.isSymbolicLink()) await visit(file);
      else if (e.isFile() && path.extname(file).toLowerCase() === '.lnk') applications.set('app:' + file, file);
    }
  };
  await Promise.all([process.env.ProgramData, process.env.APPDATA].filter(Boolean).map(r => visit(path.join(r, 'Microsoft', 'Windows', 'Start Menu', 'Programs'))));
  sendDesktop();
}

async function startTree(reset) {
  if (watcher) { watcher.close(); watcher = null; }
  if (reset) resetNext = true;
  const t = new FileTree(settings.root, { showHidden: settings.showHidden, showAppData: settings.showAppData, openBuildFolders: settings.openBuildFolders, appsUniverse: settings.appsUniverse });
  tree = t;
  await t.loadAll();
  if (tree !== t) return;
  gotSnapshot(t.snapshot(), t, true);
  // Windows tells us which file changed; re-read the folder it's in.
  let pending = new Set(), timer = null;
  try {
    watcher = fs.watch(t.root.full, { recursive: true }, (type, file) => {
      if (!file) return;
      const dir = path.dirname(path.join(t.root.full, file.toString()));
      if (!t.folders.has(t.key(dir))) return;   // somewhere we don't show (AppData, hidden folders…): ignore the noise
      pending.add(dir);
      if (timer) return;   // at most one look a second, however busy the disk is
      timer = setTimeout(async () => {
        timer = null;
        const dirs = [...pending]; pending = new Set();
        if (await t.refresh(dirs)) gotSnapshot(t.snapshot(), t, false);
      }, 800);
    });
    watcher.on('error', () => {});
  } catch (e) { console.log('watch failed:', e.message); }
}
async function refreshFolders(dirs) {
  const t = tree; if (!t) return;
  if (await t.refresh(dirs)) gotSnapshot(t.snapshot(), t, true);
}
function gotSnapshot(snap, t, urgent) {
  if (t !== tree) return;
  latest = snap;
  if (urgent || resetNext) { clearTimeout(pushTimer); pushTimer = null; return push(); }
  // Added, removed or renamed: show it within a couple of seconds, but never rebuild faster than the page can keep up.
  if (snap.shape === pushedShape || pushTimer) return;
  pushTimer = setTimeout(() => { pushTimer = null; push(); }, Math.max(1500, minGap - (Date.now() - lastPush)));
}
function push() {
  if (!pageReady || !latest) return;
  const manual = manualRefresh; manualRefresh = false;
  if (latest.json === pushedJSON && !resetNext) { if (manual) run("window.scanStatus && window.scanStatus('same')"); return; }
  revision++;
  revisionNodes.set(revision, latest.nodes);
  for (const k of revisionNodes.keys()) if (k <= revision - 6) revisionNodes.delete(k);
  pushedJSON = latest.json; pushedShape = latest.shape; lastPush = Date.now();
  const reset = resetNext; resetNext = false;
  run(`window.loadUniverse(${latest.json}, ${reset}, ${revision})`);
  if (manual) run("window.scanStatus && window.scanStatus('updated')");
}
function refreshNow() { manualRefresh = true; run("window.scanStatus && window.scanStatus('scanning')"); startTree(false); }

// ---- changing files (undo with Ctrl+Z, except deletes: those go to the Recycle Bin) -------------
const undoStack = [];
const plural = n => n === 1 ? '1 item' : `${n} items`;
const exists = p => fs.existsSync(p);
function freePath(folder, name, copy) {
  let candidate = path.join(folder, name);
  if (!exists(candidate)) return candidate;
  const ext = path.extname(name), stem = ext ? name.slice(0, -ext.length) : name;
  for (let n = 1; ; n++) {
    candidate = path.join(folder, stem + (copy ? (n === 1 ? ' - Copy' : ` - Copy (${n})`) : ` (${n + 1})`) + ext);
    if (!exists(candidate)) return candidate;
  }
}
function moveItem(from, to) {
  if (moveFile) { if (!moveFile(from, to, 2 /* COPY_ALLOWED, never replace */)) throw new Error('Move failed. Check the destination, file name and permissions.'); }
  else fs.renameSync(from, to);
}
const validName = n => typeof n === 'string' && n && !/[<>:"/\\|?*\x00-\x1f]|[. ]$/.test(n) && !/^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)/i.test(n);
const changeable = list => {
  if (list.some(n => n.system)) { report('Apps can be opened from here, not changed.'); return false; }
  if (list.some(n => n.depth === 0)) { report("That's the folder the whole universe is made of."); return false; }
  return true;
};

async function trash(list) {
  let done = 0, failed = null;
  for (const n of list) { try { await shell.trashItem(n.full); done++; } catch (e) { failed = e.message; } }
  report(failed || `Moved ${plural(done)} to the Recycle Bin`);
  refreshFolders(list.map(n => path.dirname(n.full)));
}
async function duplicate(list) {
  const made = []; let failed = null;
  for (const n of list) {
    const to = freePath(path.dirname(n.full), n.name, true);
    try { await fs.promises.cp(n.full, to, { recursive: true, errorOnExist: true, force: false }); made.push(to); } catch (e) { failed = e.message; }
  }
  if (made.length) undoStack.push({ created: made });
  report(failed || `Duplicated ${plural(made.length)} · ⌘Z to undo`);
  refreshFolders(list.map(n => path.dirname(n.full)));
}
async function moveInto(paths, folder, copy) {
  const moved = [], made = []; let failed = null;
  for (const src of paths) {
    const rel = path.relative(src, folder);
    if (!rel || (!rel.startsWith('..') && !path.isAbsolute(rel))) { failed = "A folder can't go inside itself."; continue; }
    if (!copy && path.dirname(src).toLowerCase() === folder.toLowerCase()) continue;
    const to = copy ? freePath(folder, path.basename(src), true) : path.join(folder, path.basename(src));
    if (!copy && exists(to)) { failed = `There's already an item named "${path.basename(src)}" there.`; continue; }
    try {
      if (copy) { await fs.promises.cp(src, to, { recursive: true, errorOnExist: true, force: false }); made.push(to); }
      else { moveItem(src, to); moved.push([src, to]); }
    } catch (e) { failed = e.message; }
  }
  if (moved.length) undoStack.push({ moved });
  if (made.length) undoStack.push({ created: made });
  const n = moved.length + made.length;
  if (n || failed) report(failed || `${copy ? 'Copied' : 'Moved'} ${plural(n)} to ${path.basename(folder)} · ⌘Z to undo`);
  refreshFolders([folder, ...paths.map(p => path.dirname(p))]);
}
async function undo() {
  const step = undoStack.pop();
  if (!step) return report('Nothing to undo');
  const touched = []; let failed = null;
  for (const [from, to] of (step.moved || []).reverse()) { try { moveItem(to, from); touched.push(path.dirname(from), path.dirname(to)); } catch (e) { failed = e.message; } }
  for (const p of step.created || []) { try { await shell.trashItem(p); touched.push(path.dirname(p)); } catch (e) { failed = e.message; } }
  report(failed || 'Undone');
  refreshFolders(touched);
}
let copied = [];   // Windows' own file clipboard isn't reachable from here, so copy and paste work within File Universe
function nodesOf(m) {
  const list = revisionNodes.get(Number(m.revision ?? revision));
  if (!list) return null;
  const ids = [...(Array.isArray(m.ids) ? m.ids : []), ...(m.id != null ? [m.id] : [])].map(Number);
  const out = ids.map(i => Number.isInteger(i) && i >= 0 && i < list.length ? list[i] : null);
  return out.length && out.every(Boolean) ? out : null;
}
function folderOf(m) {
  const list = revisionNodes.get(Number(m.revision ?? revision)), n = list && list[Number(m.to)];
  return n && n.isDir && !n.system ? n : null;
}

ipcMain.on('universe', async (e, m) => {
  if (!m || typeof m !== 'object') return;
  switch (m.action) {
    case 'ready':
      pageReady = true; pushedJSON = null;   // a freshly loaded page always needs the data
      sentLow = null; sentBattery = null;
      if (Array.isArray(settings.wormholes)) run(`window.setWormholes && window.setWormholes(${JSON.stringify(settings.wormholes)})`);
      run('window.setFocused && window.setFocused(true)');
      run(`window.setPrivacy && window.setPrivacy(${!!settings.privacy})`);
      sendDesktop(); updatePower(); push();
      return;
    case 'wormholes':   // your shortcuts, kept by the app so they survive restarts
      if (Array.isArray(m.list)) { settings.wormStyles = m.styles || {}; settings.wormholes = m.list.filter(x => typeof x === 'string').slice(0, 9); save(); }
      return;
    case 'launchApp': if (applications.has(m.key)) shell.openPath(applications.get(m.key)); return;
    case 'undo': return undo();
    case 'built': if (Number.isFinite(m.ms)) minGap = Math.min(60000, Math.max(4000, m.ms * 20)); return;
  }
  if (['newFolder', 'paste', 'drop', 'dropPaths'].includes(m.action)) {
    const target = folderOf(m);
    if (!target) return report('The folder changed. Try again.');
    if (m.action === 'newFolder') {
      const name = typeof m.name === 'string' && m.name.trim() ? m.name.trim() : 'New folder';
      if (!validName(name)) return report('Enter a valid folder name.');
      const to = freePath(target.full, name, false);
      try { await fs.promises.mkdir(to); undoStack.push({ created: [to] }); report(`Made ${path.basename(to)} · ⌘Z to undo`); run(`window.expectItem && window.expectItem(${JSON.stringify(path.basename(to))})`); }
      catch (err) { report(err.message); }
      return refreshFolders([target.full]);
    }
    if (m.action === 'paste') {
      const paths = copied.length ? copied : clipboard.readText().split(/\r?\n/).map(s => s.trim()).filter(p => p && /^[a-z]:[\\/]/i.test(p) && exists(p));  // drive-letter paths only: checking a \\server path would contact it
      if (!paths.length) return report('Nothing to paste. Copy some files first.');
      return moveInto(paths, target.full, true);
    }
    if (m.action === 'dropPaths') {   // dragged in from File Explorer
      const paths = (Array.isArray(m.paths) ? m.paths : []).filter(p => typeof p === 'string' && path.isAbsolute(p) && exists(p));
      const sameDrive = paths.every(p => path.parse(p).root.toLowerCase() === path.parse(target.full).root.toLowerCase());
      return paths.length && moveInto(paths, target.full, !!m.copy || !sameDrive);
    }
    const list = nodesOf(m); if (!list || !changeable(list)) return;
    return moveInto(list.map(n => n.full), target.full, !!m.copy);
  }
  const list = nodesOf(m);
  if (!list) return report('The folder changed. Select the item again.');
  const n = list[0];
  switch (m.action) {
    case 'open': list.forEach(x => shell.openPath(x.full)); break;            // files open in their usual app, folders in File Explorer
    case 'reveal': shell.showItemInFolder(n.full); break;
    case 'copy': clipboard.writeText(list.map(x => x.full).join('\r\n')); break;
    case 'copyFiles': copied = list.map(x => x.full); clipboard.writeText(copied.join('\r\n')); report(`Copied ${plural(copied.length)} · paste with Ctrl+V`); break;
    case 'trash': if (changeable(list)) trash(list); break;
    case 'duplicate': if (changeable(list)) duplicate(list); break;
    case 'quicklook': report('Quick Look is a Mac feature. Double-click to open it instead.'); break;
    case 'expand': if (await tree?.expand(list)) gotSnapshot(tree.snapshot(), tree, true); break;
    case 'rename': {
      if (!changeable([n])) break;
      if (!validName(m.name)) { report('Enter a valid file name.'); break; }
      const to = path.join(path.dirname(n.full), m.name);
      if (to === n.full) break;
      try { moveItem(n.full, to); undoStack.push({ moved: [[n.full, to]] }); report(`Renamed to ${m.name} · ⌘Z to undo`); } catch (err) { report(err.message); }
      refreshFolders([path.dirname(n.full)]);
      break;
    }
    case 'move': {
      if (!changeable(list)) break;
      const choice = await dialog.showOpenDialog(win, { title: list.length === 1 ? 'Move ' + n.name : `Move ${list.length} items`, properties: ['openDirectory'] });
      if (!choice.canceled && choice.filePaths[0]) moveInto(list.map(x => x.full), choice.filePaths[0], false);
      break;
    }
  }
});
ipcMain.on('keyboard', (e, on) => {
  if (!win) return;
  if (on && !win.isFocused()) win.focus();   // so your typing reaches the search box
  sendToBack();
});

// ---- battery: Low Power on its own while unplugged --------------------------------------------
let sentLow = null, sentBattery = null;
function updatePower() {
  const battery = powerMonitor.isOnBatteryPower();
  const low = settings.lowPower || (settings.autoBattery && battery);
  if (low !== sentLow) { sentLow = low; run(`window.setLowPower && window.setLowPower(${low})`); }
  if (battery !== sentBattery) { sentBattery = battery; run(`window.setPower && window.setPower({battery: ${battery}})`); }
}

// ---- tray menu ----------------------------------------------------------------------------
function openSearch() { if (!win) return; win.show(); win.focus(); win.webContents.focus(); sendToBack(); run('window.focusSearch && window.focusSearch()'); }
async function chooseFolder() {
  const r = await dialog.showOpenDialog({ title: 'Show this folder as your universe', defaultPath: settings.root, properties: ['openDirectory'] });
  if (r.canceled || !r.filePaths[0]) return;
  settings.root = r.filePaths[0]; save();
  startTree(true);
}
function buildTray() {
  const icon = nativeImage.createFromPath(path.join(__dirname, 'tray.png'));
  tray = new Tray(icon);
  tray.setToolTip('File Universe');
  const scanToggle = (label, key) => ({ label, type: 'checkbox', checked: !!settings[key], click: i => { settings[key] = i.checked; save(); startTree(false); } });
  const menu = () => Menu.buildFromTemplate([
    { label: 'Search…', click: openSearch },
    { label: 'New Wormhole…', click: () => { win.show(); win.focus(); win.webContents.focus(); run('window.newWormhole && window.newWormhole()'); } },
    { label: 'Refresh Universe', click: refreshNow },
    { label: 'Choose Folder…', click: chooseFolder },
    { label: 'Use My Whole User Folder', click: () => { settings.root = os.homedir(); save(); startTree(true); } },
    { type: 'separator' },
    { label: 'Show', submenu: [scanToggle('Hidden Files', 'showHidden'), scanToggle('AppData Folder', 'showAppData'), scanToggle('Inside Build Folders', 'openBuildFolders'), scanToggle('Applications Universe', 'appsUniverse')] },
    { label: 'Privacy Mode', type: 'checkbox', checked: !!settings.privacy, click: i => { settings.privacy = i.checked; save(); run(`window.setPrivacy && window.setPrivacy(${i.checked})`); } },
    { type: 'separator' },
    { label: 'Low Power Mode', type: 'checkbox', checked: settings.lowPower, click: i => { settings.lowPower = i.checked; save(); updatePower(); } },
    { label: 'Save Battery When Unplugged', type: 'checkbox', checked: settings.autoBattery, click: i => { settings.autoBattery = i.checked; save(); updatePower(); } },
    { type: 'separator' },
    { label: 'Show Clock and Greeting', type: 'checkbox', checked: settings.clock !== false, click: i => { settings.clock = i.checked; save(); sendDesktop(); } },
    { label: 'Clock Appearance…', click: () => { win.show(); win.focus(); win.webContents.focus(); run('window.clockAppearance?.()'); } },
    { label: 'Back to Beginning', click: () => run('window.backToBeginning?.()') },
    { label: 'Start with Windows', type: 'checkbox', checked: app.getLoginItemSettings().openAtLogin, click: i => app.setLoginItemSettings({ openAtLogin: i.checked }) },
    { type: 'separator' },
    { label: 'Quit File Universe', click: () => app.quit() },
  ]);
  tray.setContextMenu(menu());
  tray.on('click', () => tray.popUpContextMenu(menu()));
}

// ---- power: stop drawing when the screen is off or locked ----------------------------------
const setAsleep = v => run(`window.setPaused && window.setPaused(${v})`);

app.whenReady().then(() => {
  Menu.setApplicationMenu(null);
  createWindow();
  loadAppList();
  buildTray();
  startTree(false);
  setInterval(async () => { if (tree) { await tree.run(() => tree.loadApps()); gotSnapshot(tree.snapshot(), tree, true); } }, 5 * 60 * 1000);
  screen.on('display-metrics-changed', fitToScreen);
  screen.on('display-added', fitToScreen);
  screen.on('display-removed', fitToScreen);
  powerMonitor.on('suspend', () => setAsleep(true));
  powerMonitor.on('lock-screen', () => setAsleep(true));
  powerMonitor.on('resume', () => setAsleep(false));
  powerMonitor.on('unlock-screen', () => setAsleep(false));
  powerMonitor.on('on-battery', updatePower);
  powerMonitor.on('on-ac', updatePower);
  setInterval(sendToBack, 4000);   // in case something nudged it forward
});
app.on('second-instance', openSearch);
app.on('window-all-closed', () => app.quit());
