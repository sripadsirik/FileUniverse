// Runs after `npm run package`: trims what the Windows app doesn't need, adds the read-me, and zips it up.
const fs = require('fs');
const path = require('path');
const { execFileSync } = require('child_process');

const out = path.join(__dirname, 'dist', 'FileUniverse-win32-x64');
const app = path.join(out, 'resources', 'app');
const mods = path.join(app, 'node_modules');

// koffi ships native code for every platform; only Windows x64 is needed here
const builds = path.join(mods, 'koffi', 'build', 'koffi');
for (const d of fs.existsSync(builds) ? fs.readdirSync(builds) : []) if (d !== 'win32_x64') fs.rmSync(path.join(builds, d), { recursive: true, force: true });
// leftovers from the build tools
for (const d of fs.readdirSync(mods)) if (d !== 'koffi') fs.rmSync(path.join(mods, d), { recursive: true, force: true });
fs.rmSync(path.join(app, 'finish-package.js'), { force: true });

fs.copyFileSync(path.join(__dirname, 'README.txt'), path.join(out, 'README.txt'));
fs.copyFileSync(path.join(__dirname, '..', 'THIRD_PARTY_NOTICES.md'), path.join(out, 'THIRD_PARTY_NOTICES.md'));

const zip = path.join(__dirname, 'dist', 'FileUniverse-win32-x64.zip');
fs.rmSync(zip, { force: true });
try {
  if (process.platform === 'win32') execFileSync('powershell', ['-NoProfile', '-Command', `Compress-Archive -Path '${out}' -DestinationPath '${zip}'`], { stdio: 'inherit' });
  else execFileSync('zip', ['-qry', zip, 'FileUniverse-win32-x64'], { cwd: path.dirname(out), stdio: 'inherit' });
  console.log('Wrote ' + path.relative(process.cwd(), zip));
} catch (e) { console.log('Built ' + out + ' (zip it yourself: ' + e.message + ')'); }
