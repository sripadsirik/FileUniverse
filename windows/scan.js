// Walks a folder breadth-first and returns it in the compact column format the universe page reads.
const fs = require('fs');
const path = require('path');
const os = require('os');

const MAX_NODES = 150000;
const MAX_DEPTH = 16;

// Folders full of machine-made files: shown as a single planet, never opened up.
const COLLAPSE = new Set([
  'node_modules', 'Pods', 'DerivedData', '__pycache__', 'site-packages', 'venv', 'env', 'bower_components',
  'vendor', '.build', 'build', 'dist', 'target', 'Carthage', 'Caches', '$RECYCLE.BIN', 'System Volume Information',
]);
// Windows keeps app data and old compatibility links in your user folder. Skip them there.
const SKIP_AT_HOME = new Set([
  'AppData', 'Application Data', 'Local Settings', 'NetHood', 'PrintHood', 'Recent', 'SendTo', 'Start Menu',
  'Templates', 'Cookies', 'My Documents', 'IntelGraphicsProfiles', 'MicrosoftEdgeBackups', 'Library', 'Applications',
]);

async function scan(root) {
  const home = path.resolve(os.homedir()).toLowerCase();
  const isHome = path.resolve(root).toLowerCase() === home;
  const rootName = path.basename(path.resolve(root)) || root;
  const parent = [-1], dir = [1], size = [0], modified = [0], name = [rootName], paths = [root];
  const queue = [[root, 0, 0]];
  let head = 0, truncated = false;

  outer: while (head < queue.length) {
    const [p, id, depth] = queue[head++];
    let ents;
    try { ents = await fs.promises.readdir(p, { withFileTypes: true }); } catch { continue; }
    ents = ents.filter(e => !e.name.startsWith('.') && !e.isSymbolicLink() && !/^(desktop\.ini|thumbs\.db|~\$.*)$/i.test(e.name)
      && !(isHome && depth === 0 && (SKIP_AT_HOME.has(e.name) || /^ntuser/i.test(e.name) || /\.(ini|dat|log\d*|blf|regtrans-ms)$/i.test(e.name))));
    ents.sort((a, b) => a.name.localeCompare(b.name, undefined, { numeric: true, sensitivity: 'base' }));
    const stats = await Promise.all(ents.map(e => fs.promises.stat(path.join(p, e.name)).catch(() => null)));
    for (let i = 0; i < ents.length; i++) {
      if (name.length >= MAX_NODES) { truncated = true; break outer; }
      const e = ents[i], full = path.join(p, e.name);
      const isDir = e.isDirectory() && !COLLAPSE.has(e.name) && !/\.(app|bundle|photoslibrary)$/i.test(e.name);
      const nid = name.length;
      parent.push(id); dir.push(isDir ? 1 : 0); size.push(e.isFile() ? stats[i]?.size || 0 : 0); modified.push(Math.floor((stats[i]?.mtimeMs || 0) / 1000)); name.push(e.name); paths.push(full);
      if (isDir && depth + 1 < MAX_DEPTH) queue.push([full, nid, depth + 1]);
    }
  }
  return { json: JSON.stringify({ rootKey: path.resolve(root), rootName, modified, truncated, parent, dir, size, name }), paths };
}

module.exports = { scan };
