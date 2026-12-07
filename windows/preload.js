// The universe page talks to its host through window.webkit.messageHandlers.universe (that's how the Mac app works).
// Here we provide the same thing, backed by Electron.
const { contextBridge, ipcRenderer, webUtils } = require('electron');

contextBridge.exposeInMainWorld('webkit', {
  messageHandlers: { universe: { postMessage: (m) => ipcRenderer.send('universe', m) } },
});
contextBridge.exposeInMainWorld('fileUniverseHost', {
  platform: 'win',
  keyboard: (on) => ipcRenderer.send('keyboard', !!on),   // the wallpaper only takes typing while you search
  pathsOf: (files) => files.map(f => { try { return webUtils.getPathForFile(f); } catch { return ''; } }).filter(Boolean),   // files dragged in from File Explorer
});
