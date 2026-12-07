// Your files, kept in memory as a tree, so a change on disk only re-reads the folder it happened in.
// Hands the universe page the compact column format it reads.
const fs = require('fs');
const path = require('path');
const os = require('os');

const FIRST_LOOK = 150000;   // loaded up front, nearest the top first
const LOOK_INSIDE = 25000;   // added when you fly to a folder that isn't loaded yet
const FRESH_FOLDER = 5000;   // read straight away when a new folder appears

// Folders full of machine-made files: shown as a single planet unless you ask to see inside.
const COLLAPSE = new Set([
  'node_modules', 'Pods', 'DerivedData', '__pycache__', 'site-packages', 'venv', 'env', 'bower_components',
  'vendor', '.build', 'build', 'dist', 'target', 'Carthage', 'Caches', '.git', '$RECYCLE.BIN', 'System Volume Information',
]);
// Windows keeps app data and old compatibility links in your user folder. Skip them there.
const SKIP_AT_HOME = new Set([
  'Application Data', 'Local Settings', 'NetHood', 'PrintHood', 'Recent', 'SendTo', 'Start Menu',
  'Templates', 'Cookies', 'My Documents', 'IntelGraphicsProfiles', 'MicrosoftEdgeBackups', 'Library', 'Applications',
]);

class Node {
  constructor(full, name, depth, isDir, size, modified) {
    Object.assign(this, { full, name, depth, isDir, size, modified, children: null, system: false });
  }
}

class FileTree {
  constructor(root, options = {}) {
    this.options = { showHidden: false, showAppData: false, openBuildFolders: false, appsUniverse: true, ...options };
    const full = path.resolve(root);
    this.isHome = full.toLowerCase() === path.resolve(os.homedir()).toLowerCase();
    this.root = new Node(full, path.basename(full) || full, 0, true, 0, 0);
    this.folders = new Map();   // folder path (lower case) → node
    this.apps = null;
    this.chain = Promise.resolve();   // one change at a time
  }
  key(p) { return path.resolve(p).toLowerCase(); }
  run(fn) { const next = this.chain.then(fn, fn); this.chain = next.catch(() => {}); return next; }

  async list(dir) {
    let ents;
    try { ents = await fs.promises.readdir(dir.full, { withFileTypes: true }); } catch { return null; }
    const o = this.options;
    ents = ents.filter(e => (o.showHidden || !e.name.startsWith('.')) && !e.isSymbolicLink() && !/^(desktop\.ini|thumbs\.db|~\$.*)$/i.test(e.name)
      && !(this.isHome && dir === this.root && ((!o.showAppData && e.name === 'AppData') || SKIP_AT_HOME.has(e.name) || /^ntuser/i.test(e.name) || /\.(ini|dat|log\d*|blf|regtrans-ms)$/i.test(e.name))));
    ents.sort((a, b) => a.name.localeCompare(b.name, undefined, { numeric: true, sensitivity: 'base' }));
    const stats = await Promise.all(ents.map(e => fs.promises.stat(path.join(dir.full, e.name)).catch(() => null)));
    return ents.map((e, i) => {
      const isDir = e.isDirectory() && (o.openBuildFolders || !COLLAPSE.has(e.name)) && !/\.(app|bundle|photoslibrary)$/i.test(e.name);
      return new Node(path.join(dir.full, e.name), e.name, dir.depth + 1, isDir, e.isFile() ? stats[i]?.size || 0 : 0, Math.floor((stats[i]?.mtimeMs || 0) / 1000));
    });
  }

  // Breadth-first, so when there's a lot we keep what's nearest the top. Folders past the budget stay unloaded.
  async fill(start, budget) {
    const queue = start.slice(); let head = 0, added = 0;
    while (head < queue.length && added < budget) {
      const dir = queue[head++];
      if (!dir.isDir || dir.children) continue;
      const kids = (await this.list(dir)) || [];
      dir.children = kids; added += kids.length;
      for (const k of kids) if (k.isDir) { this.folders.set(this.key(k.full), k); queue.push(k); }
    }
  }
  forget(n) { if (!n.isDir) return; this.folders.delete(this.key(n.full)); for (const k of n.children || []) this.forget(k); }

  loadAll() {
    return this.run(async () => {
      this.root.children = null; this.folders = new Map([[this.key(this.root.full), this.root]]);
      await this.fill([this.root], FIRST_LOOK);
      await this.loadApps();
    });
  }

  // Re-read folders that changed on disk. Resolves true if anything at all differs.
  refresh(dirs) {
    return this.run(async () => {
      let changed = false;
      for (const d of new Set(dirs.map(x => this.key(x)))) { const n = this.folders.get(d); if (n) changed = (await this.relist(n)) || changed; }
      return changed;
    });
  }
  async relist(dir) {
    const old = dir.children; if (!dir.isDir || !old) return false;
    const fresh = await this.list(dir); if (!fresh) return false;
    const byName = new Map(old.map(k => [k.name, k]));
    let changed = fresh.length !== old.length; const merged = [], born = [];
    fresh.forEach((f, i) => {
      const o = byName.get(f.name);
      if (o) {
        byName.delete(f.name);
        if (o.isDir === f.isDir) {
          if (o.size !== f.size || o.modified !== f.modified) { o.size = f.size; o.modified = f.modified; changed = true; }
          if (old[i] !== o) changed = true;
          merged.push(o); return;
        }
        this.forget(o);
      }
      changed = true; merged.push(f);
      if (f.isDir) { this.folders.set(this.key(f.full), f); born.push(f); }
    });
    for (const gone of byName.values()) this.forget(gone);
    dir.children = merged;
    if (born.length) await this.fill(born, FRESH_FOLDER);
    return changed;
  }

  // Load a folder that wasn't loaded yet, because you went to it.
  expand(nodes) {
    return this.run(async () => {
      let grew = false;
      for (const n of nodes) if (n.isDir && !n.children && !n.system) { await this.fill([n], LOOK_INSIDE); grew = true; }
      return grew;
    });
  }

  // Start-menu shortcuts become planets in an Applications universe.
  async loadApps() {
    if (!this.options.appsUniverse) { this.apps = null; return; }
    const kids = [], seen = new Set();
    const visit = async folder => {
      const ents = await fs.promises.readdir(folder, { withFileTypes: true }).catch(() => []);
      for (const e of ents) {
        const full = path.join(folder, e.name);
        if (e.isDirectory() && !e.isSymbolicLink()) await visit(full);
        else if (e.isFile() && /\.lnk$/i.test(e.name) && !seen.has(e.name.toLowerCase())) {
          seen.add(e.name.toLowerCase());
          const n = new Node(full, e.name, 2, false, 0, 0); n.system = true; kids.push(n);
        }
      }
    };
    for (const root of [process.env.ProgramData, process.env.APPDATA].filter(Boolean)) await visit(path.join(root, 'Microsoft', 'Windows', 'Start Menu', 'Programs'));
    kids.sort((a, b) => a.name.localeCompare(b.name, undefined, { numeric: true, sensitivity: 'base' }));
    const node = new Node(path.join(process.env.ProgramData || 'C:\\ProgramData', 'Microsoft', 'Windows', 'Start Menu', 'Programs'), 'Applications', 1, true, 0, 0);
    node.children = kids; node.system = true; this.apps = node;
  }

  snapshot() {
    const parent = [], dir = [], size = [], name = [], modified = [], nodes = [], partial = [], system = [];
    const queue = [[this.root, -1]]; let head = 0, shape = 2166136261;
    const mix = s => { for (let i = 0; i < s.length; i++) { shape ^= s.charCodeAt(i); shape = Math.imul(shape, 16777619); } };
    while (head < queue.length) {
      const [n, p] = queue[head++], id = nodes.length;
      nodes.push(n); parent.push(p); dir.push(n.isDir ? 1 : 0); size.push(n.size); name.push(n.name); modified.push(n.modified);
      mix(p + (n.isDir ? '/' : ':') + n.name + '\n');
      if (n.system && (p < 0 || !nodes[p].system)) system.push(id);
      if (!n.isDir) continue;
      if (!n.children) { partial.push(id); mix('?'); continue; }
      for (const k of n.children) queue.push([k, id]);
      if (n === this.root && this.apps) queue.push([this.apps, id]);
    }
    const json = JSON.stringify({ rootKey: this.root.full, rootName: this.root.name, truncated: partial.length > 0, parent, dir, size, modified, name, partial, system });
    return { json, nodes, shape: shape >>> 0 };
  }
}

module.exports = { FileTree, Node };
