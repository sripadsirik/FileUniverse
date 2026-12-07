// File Universe for Windows: a live wallpaper that turns your files into a multiverse.
// A borderless window sits at the very back (above the desktop icons, below every app) and shows the universe.
const { app, BrowserWindow, Tray, Menu, nativeImage, shell, clipboard, dialog, ipcMain, screen, powerMonitor } = require('electron');
const path = require('path');
const fs = require('fs');
const os = require('os');
const { scan } = require('./scan');

if (!app.requestSingleInstanceLock()) { app.quit(); process.exit(0); }

const settingsFile = path.join(app.getPath('userData'), 'settings.json');
const settings = { root: os.homedir(), lowPower: false };
try { Object.assign(settings, JSON.parse(fs.readFileSync(settingsFile, 'utf8'))); } catch {}
const save = () => { try { fs.mkdirSync(path.dirname(settingsFile), { recursive: true }); fs.writeFileSync(settingsFile, JSON.stringify(settings, null, 2)); } catch {} };

let win = null, tray = null;
let paths = [], latestJSON = null, pushedJSON = null, pageReady = false, resetNext = false;
let scanning = false, scanAgain = false, asleep = false, manualRefresh = false;

// ---- keep the window behind every other window -------------------------------------------
let SetWindowPos = null;
if (process.platform === 'win32') {
  try {
    const koffi = require('koffi');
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

function run(js) { if (win && !win.isDestroyed()) win.webContents.executeJavaScript(js).catch(e => console.log('page error:', e.message)); }

function fitToScreen() {
  if (!win) return;
  const { bounds } = screen.getPrimaryDisplay();
  win.setBounds(bounds);
}

function createWindow() {
  const { bounds } = screen.getPrimaryDisplay();
  win = new BrowserWindow({
    ...bounds, frame: false, resizable: false, movable: false, minimizable: false, maximizable: false, fullscreenable: false,
    skipTaskbar: true, focusable: true, show: false, hasShadow: false, backgroundColor: '#000000', title: 'File Universe',
    webPreferences: { preload: path.join(__dirname, 'preload.js'), contextIsolation: true, sandbox: false, backgroundThrottling: false },
  });
  win.setMenu(null);
  win.loadFile(path.join(__dirname, 'web', 'universe.html'));
  win.once('ready-to-show', () => { win.showInactive(); sendToBack(); });
  for (const ev of ['focus', 'show', 'restore']) win.on(ev, sendToBack);   // clicking it must never bring it in front of your apps
  win.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
  win.webContents.on('will-navigate', e => e.preventDefault());
  win.webContents.on('render-process-gone', () => { pageReady = false; pushedJSON = null; win.reload(); });   // bring it back if the page ever crashes
}

// ---- data -------------------------------------------------------------------------------
async function rescan() {
  if (scanning) { scanAgain = true; return; }
  scanning = true;
  let result = null;
  try { result = await scan(settings.root); } catch (e) { console.log('scan failed:', e.message); }
  scanning = false;
  if (scanAgain) { scanAgain = false; return rescan(); }
  if (!result) return;
  paths = result.paths; latestJSON = result.json;
  push();
}
function push() {
  if (!pageReady || !latestJSON) return;
  const manual = manualRefresh; manualRefresh = false;
  if (latestJSON === pushedJSON && !resetNext) { if (manual) run("window.scanStatus && window.scanStatus('same')"); return; }
  pushedJSON = latestJSON;
  const reset = resetNext; resetNext = false;
  run(`window.loadUniverse(${latestJSON}, ${reset})`);
  if (manual) run("window.scanStatus && window.scanStatus('updated')");
}
function refreshNow() { manualRefresh = true; run("window.scanStatus && window.scanStatus('scanning')"); rescan(); }

ipcMain.on('universe', (e, m) => {
  if (!m || typeof m !== 'object') return;
  if (m.action === 'ready') {
    pageReady = true;
    pushedJSON = null;   // a freshly loaded page always needs the data
    if (settings.lowPower) run('window.setLowPower(true)');
    if (Array.isArray(settings.wormholes)) run(`window.setWormholes && window.setWormholes(${JSON.stringify(settings.wormholes)})`);
    run('window.setFocused && window.setFocused(true)');
    push();
    return;
  }
  if (m.action === 'wormholes') {   // your shortcuts, kept by the app so they survive restarts
    if (Array.isArray(m.list)) { settings.wormholes = m.list.filter(x => typeof x === 'string').slice(0, 9); save(); }
    return;
  }
  const id = Number(m.id);
  if (!Number.isInteger(id) || id < 0 || id >= paths.length) return;   // the page only ever sends an id
  const p = paths[id];
  if (m.action === 'open') shell.openPath(p);            // files open in their usual app, folders in File Explorer
  else if (m.action === 'reveal') shell.showItemInFolder(p);
  else if (m.action === 'copy') clipboard.writeText(p);
});
ipcMain.on('keyboard', (e, on) => {
  if (!win) return;
  if (on && !win.isFocused()) win.focus();   // so your typing reaches the search box
  sendToBack();
});

// ---- tray menu ----------------------------------------------------------------------------
function openSearch() { if (!win) return; win.show(); win.focus(); win.webContents.focus(); sendToBack(); run('window.focusSearch && window.focusSearch()'); }
async function chooseFolder() {
  const r = await dialog.showOpenDialog({ title: 'Show this folder as your universe', defaultPath: settings.root, properties: ['openDirectory'] });
  if (r.canceled || !r.filePaths[0]) return;
  settings.root = r.filePaths[0]; save();
  resetNext = true; rescan();
}
function buildTray() {
  const icon = nativeImage.createFromPath(path.join(__dirname, 'tray.png'));
  tray = new Tray(icon);
  tray.setToolTip('File Universe');
  const menu = () => Menu.buildFromTemplate([
    { label: 'Search…', click: openSearch },
    { label: 'Refresh Universe', click: refreshNow },
    { label: 'Choose Folder…', click: chooseFolder },
    { label: 'Use My Whole User Folder', click: () => { settings.root = os.homedir(); save(); resetNext = true; rescan(); } },
    { type: 'separator' },
    { label: 'Low Power Mode', type: 'checkbox', checked: settings.lowPower, click: (i) => { settings.lowPower = i.checked; save(); run(`window.setLowPower(${settings.lowPower})`); } },
    { label: 'Start with Windows', type: 'checkbox', checked: app.getLoginItemSettings().openAtLogin, click: (i) => app.setLoginItemSettings({ openAtLogin: i.checked }) },
    { type: 'separator' },
    { label: 'Quit File Universe', click: () => app.quit() },
  ]);
  tray.setContextMenu(menu());
  tray.on('click', () => tray.popUpContextMenu(menu()));
}

// ---- power: stop drawing when the screen is off or locked ----------------------------------
function setAsleep(v) { asleep = v; run(`window.setPaused && window.setPaused(${asleep})`); }

app.whenReady().then(() => {
  Menu.setApplicationMenu(null);
  createWindow();
  buildTray();
  rescan();
  setInterval(rescan, 5 * 60 * 1000);
  screen.on('display-metrics-changed', fitToScreen);
  screen.on('display-added', fitToScreen);
  screen.on('display-removed', fitToScreen);
  powerMonitor.on('suspend', () => setAsleep(true));
  powerMonitor.on('lock-screen', () => setAsleep(true));
  powerMonitor.on('resume', () => setAsleep(false));
  powerMonitor.on('unlock-screen', () => setAsleep(false));
  setInterval(sendToBack, 4000);   // in case something nudged it forward
});
app.on('second-instance', openSearch);
app.on('window-all-closed', () => app.quit());
