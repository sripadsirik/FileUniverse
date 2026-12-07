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
let revision = 0;
const applications = new Map();
async function loadApps() {
  const roots = [process.env.ProgramData, process.env.APPDATA].filter(Boolean);
  async function visit(folder) {
    const entries = await fs.promises.readdir(folder, {withFileTypes:true}).catch(() => []);
    for (const item of entries) {
      const file = path.join(folder, item.name);
      if (item.isDirectory() && !item.isSymbolicLink()) await visit(file);
      else if (item.isFile() && path.extname(file).toLowerCase() === '.lnk') applications.set('app:' + file, file);
    }
  }
  await Promise.all(roots.map(root => visit(path.join(root, 'Microsoft', 'Windows', 'Start Menu', 'Programs'))));
  sendDesktop();
}
function sendDesktop() {
  const apps = Array.from(applications, ([key,file]) => ({key,name:path.basename(file,'.lnk')}));
  const config = {apps, wormStyles:settings.wormStyles, name:os.userInfo().username, clock:settings.clock !== false};
  run('window.setDesktop(' + JSON.stringify(config) + ')');
}
function report(message) { run('window.actionMessage(' + JSON.stringify(message) + ')'); }
async function changeItem(m, source) {
  if (!m.id || m.revision !== revision) return report('The folder changed. Select the item again.');
  let destination;
  if (m.action === 'rename') {
    const name = m.name;
    if (typeof name !== 'string' || !name || /[<>:"/\\|?*\x00-\x1f]|[. ]$/.test(name) || /^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)/i.test(name)) return report('Enter a valid file name.');
    destination = path.join(path.dirname(source), name);
  } else {
    const choice = await dialog.showOpenDialog(win, {title:'Move ' + path.basename(source),properties:['openDirectory']});
    if (choice.canceled) return;
    destination = path.join(choice.filePaths[0],path.basename(source));
  }
  if (destination === source) return;
  try {
    // Without MOVEFILE_REPLACE_EXISTING, Windows refuses a name collision atomically.
    if (!moveFile(source, destination, 2)) throw new Error('Move failed. Check the destination, file name and permissions.');
    report(m.action === 'rename' ? 'Item renamed' : 'Item moved');
    await rescan();
  } catch (error) { report(error.message); }
}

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
  win.loadFile(path.join(app.isPackaged ? process.resourcesPath : path.dirname(__dirname), 'web', 'universe.html'));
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
  revision++;
  pushedJSON = latestJSON;
  const reset = resetNext; resetNext = false;
  run(`window.loadUniverse(${latestJSON}, ${reset}, ${revision})`);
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
    sendDesktop();
    push();
    return;
  }
  if (m.action === 'wormholes') {   // your shortcuts, kept by the app so they survive restarts
    if (Array.isArray(m.list)) { settings.wormStyles = m.styles || {}; settings.wormholes = m.list.filter(x => typeof x === 'string').slice(0, 9); save(); }
    return;
  }
  if (m.action === 'launchApp' && applications.has(m.key)) { shell.openPath(applications.get(m.key)); return; }
  const id = Number(m.id);
  if (!Number.isInteger(id) || id < 0 || id >= paths.length) return;   // the page only ever sends an id
  const p = paths[id];
  if (m.action === 'move' || m.action === 'rename') { changeItem(m,p).catch(error => report(error.message)); return; }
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
    { label: 'New Wormhole…', click: () => { win.show(); win.focus(); win.webContents.focus(); run('window.newWormhole && window.newWormhole()'); } },
    { label: 'Refresh Universe', click: refreshNow },
    { label: 'Choose Folder…', click: chooseFolder },
    { label: 'Use My Whole User Folder', click: () => { settings.root = os.homedir(); save(); resetNext = true; rescan(); } },
    { type: 'separator' },
    { label: 'Low Power Mode', type: 'checkbox', checked: settings.lowPower, click: (i) => { settings.lowPower = i.checked; save(); run(`window.setLowPower(${settings.lowPower})`); } },
    { label: 'Clock Appearance…', click: () => { win.show(); win.focus(); win.webContents.focus(); run('window.clockAppearance?.()'); } },
    { label: 'Back to Beginning', click: () => run('window.backToBeginning?.()') },
    { label: 'Show Clock and Greeting', type:'checkbox', checked:settings.clock !== false, click:i => { settings.clock = i.checked; save(); sendDesktop(); } },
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
  loadApps();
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
