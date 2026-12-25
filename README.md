# File Universe

A live wallpaper that turns your files into a multiverse you can fly through. Your folders become universes,
galaxies and star systems, and every file is a planet. It isn't just to look at: you can search, open, rename,
move, copy, delete and drag files around from inside it.

Runs on macOS 13+ and Windows 10/11. Everything happens on your computer: File Universe never connects to the internet.

## How your files become a universe

| Your files | In the universe |
|---|---|
| The folder you pick (your home folder by default) | **You**: a home star at the centre, with your loose files orbiting it |
| Each folder inside it (Desktop, Documents…) | A **universe**, glowing in its own colour |
| Folders inside those | **Galaxies**, each with a black hole at its core holding that folder's loose files |
| Folders inside a galaxy | **Star systems**. Bigger folders are bigger stars, from red dwarfs up to blue giants |
| Anything deeper | **Ringed giants** with their files as moons, as deep as your folders go |
| Files | **Planets**, and the kind of world matches the kind of file |
| Your apps | Planets in their own **Applications** universe |
| iCloud Drive and other drives (Mac) | Universes of their own, in cool blues. Plug in a drive and its universe appears |

- **Planet types:** photos are ocean worlds, PDFs desert worlds, documents ice worlds, slides lava worlds,
  spreadsheets jungle worlds, code crystal worlds, videos nebula giants, music golden giants, apps forge worlds,
  and everything else rock moons.
- **A galaxy's colour** shows what's mostly in it: blue for photos, violet for code, pink for video and slides,
  gold for music, teal for spreadsheets.
- **Its shape** shows how it's organised. Lots of subfolders make a spiral, only files make an elliptical,
  and a messy mix makes an irregular galaxy.
- **Nebulae** glow beside the folders using the most disk space. Click one for a breakdown by size.
- **Wormholes** are your shortcuts. Pin anything, then press 1–9 or click it in the dock to fly through a tunnel
  straight there.

## Install

### Mac

You build it yourself. It's free, takes about a minute, and you don't need Xcode.

1. **Get the code.** On this page click **Code → Download ZIP**, then double-click the zip to unpack it.
   Or, if you use git: `git clone https://github.com/sripadsirik/FileUniverse.git`
2. **Build it.** Open Terminal, type `cd ` (with a space after it), drag the unpacked folder onto the Terminal
   window, and press Return. Then run `./build.sh`.
   The first time, macOS may ask to install the free Command Line Tools. Click **Install**, wait for it to finish,
   then run `./build.sh` again.
3. **Start it.** Run `open FileUniverse.app`. Your desktop turns into the universe, and a ✦ appears in the menu bar.
4. **Let it see your files.** macOS asks whether File Universe can see your Desktop, Documents and Downloads, and
   later any drive you plug in. Click **Allow** each time.

To start it when you log in: move `FileUniverse.app` into Applications, then go to System Settings → General → Login Items → **+**.

**To update:** quit from the ✦ menu, get the new code (download the ZIP again, or `git pull`), run `./build.sh`, then
`open FileUniverse.app`. If you moved it to Applications, replace that copy with the new one. Because you built it
yourself, macOS asks for permission to see your folders again after each update.

**If something goes wrong:**

| Problem | Fix |
|---|---|
| `permission denied` when you run `./build.sh` | Run `bash build.sh` instead |
| The build fails | Check you're on macOS 13 or later, update the Command Line Tools in System Settings → General → Software Update, and try again |
| A folder looks empty or is missing | You probably clicked **Don't Allow**. Go to System Settings → Privacy & Security → Files and Folders, turn on File Universe's switches, then pick **Refresh Universe** from the ✦ menu |
| You can't find the ✦ | On a MacBook with a notch, a full menu bar can hide it. Quit a few other menu bar apps, or quit File Universe from Terminal with `pkill -x FileUniverse` |
| Your desktop icons are gone | They're underneath the universe. Quit File Universe and they're back |

### Windows

Download `FileUniverse-win32-x64.zip` from [Releases](../../releases), unzip it somewhere you'll keep it, and run
`FileUniverse.exe`. Windows may warn that the app isn't signed: click **More info**, then **Run anyway**.
The star icon in the system tray has the menu.

To build it yourself instead: in `windows/`, run `npm install`, then `npm start` to try it or `npm run package` to build it.

## Using it

When it starts you're at your home star. Click it to set off the Big Bang and watch your universes form.

### Getting around

| Do this | What happens |
|---|---|
| Click something | Fly there |
| Double-click | Open the file, or open the folder in Finder or File Explorer |
| Right-click | Everything else: Quick Look, rename, move, duplicate, copy, paste, new folder, Trash, pin as a wormhole |
| Drag | Look around |
| Two-finger scroll | Pan |
| Pinch, or ⌘/Ctrl + scroll | Zoom. Keep zooming out at the edge to go up a level |
| Esc, or click empty space | Up one level |
| H, or double-click empty space | Back to the beginning |
| / or ⌘F | Search your files and apps (see below). Enter flies there, ⌘Enter opens it |
| 1–9, or the dock at the bottom | Travel through a wormhole |
| ← → | Next or previous item at this level |
| ↑ ↓ | Out to the parent folder, or in to the first thing inside |
| Enter | Fly to the item the arrow keys picked |
| W A S D, Q E | Fly freely. Hold Shift to go faster |

Leave it alone for 20 seconds and it drifts around your universe by itself, like a screensaver.

### Working with files

Everything inside the folder you're looking at is listed in the panel on the right. Click **List** for columns
(name, date, size, kind) that you can sort by clicking their headings.

| Shortcut (Ctrl on Windows) | What it does |
|---|---|
| ⌘-click, ⇧-click | Pick several items, in the panel or in space |
| ⌘A | Pick everything here |
| Space | Quick Look (Mac) |
| ⌘I | Get Info (see below) |
| ⌘O | Open |
| ⌘D | Duplicate |
| ⌘C, then ⌘V | Copy and paste files. On a Mac this works with Finder too; on Windows, only within File Universe |
| ⇧⌘N | New folder |
| ⌘⌫ | Move to Trash (Recycle Bin on Windows) |
| ⌘Z | Undo the last change |

**Drag and drop:** drag items from the panel onto any planet, star, galaxy or folder to move them there.
Hold ⌥ (Alt) to copy instead. You can also drag files in from Finder or File Explorer.

### Search

Type part of a name, or add filters, and combine them however you like:

| Filter | Finds |
|---|---|
| `kind:pdf` | One kind: `photo`, `pdf`, `doc`, `slides`, `sheet`, `code`, `video`, `audio`, `app`, `folder`, `archive` |
| `date:week` | Changed `today`, `yesterday`, this `week`, `month` or `year`, in a year like `2024`, or `older` than a year |
| `size:>100mb` | Bigger than that. `size:<1mb` is smaller |
| `tag:red` | Tagged with that colour or tag name (Mac) |

Everything that matches **lights up as a constellation** in space, so you can see where it all is. The pill under the
search button says how many matches and clears them. Click ☆ to save a search: saved searches wait at the top when
you open search again.

On a Mac, search uses Spotlight too, so it also finds words **inside** your documents and things in folders that haven't
loaded yet. Pick one of those and it loads the folders on the way and flies you there.

### Get Info

Press ⌘I, or right-click and pick **Get Info**. A panel shows the item as a planet. It holds a real preview for photos,
PDFs and documents, and lists the kind, size, where it is, when it was made, changed and last opened, the size of a
photo and the length of a video, where a download came from, and who can change it. For a drive it shows how much
space is free. It follows you as you fly around.

From there, or from the right-click menu (Mac): colour **tags**, **Open With** another app, **Compress** to a zip,
**Uncompress** zip, tar and 7z archives, **Share**, **AirDrop**, and **Eject** a drive. Tags, compressing and
uncompressing can be undone with ⌘Z.

### List view

Click **List** in the panel to browse like Finder's list view:

| Key | What it does |
|---|---|
| ↑ ↓ | Move through the list. Hold ⇧ to pick a run |
| ← → | Out to the folder above, or into a folder |
| Type a name | Jump to it |
| Enter | Rename it in place |
| ⌘↓ / ⌘↑ | Go inside (or open a file) / go up |

A strip under the list shows the item you're on, with its preview. While List view is on, letters jump to names
instead of flying with W A S D.

## Live updates

Changes show up within a couple of seconds, whether you make them here, in Finder, or in any other app.
It loads the folders nearest the top first. Deeper folders load as you fly to them, so even a huge drive starts fast.

## The ✦ menu

On a Mac it's in the menu bar. On Windows it's the star in the system tray.

- **Search** and **New Wormhole.**
- **Refresh Universe:** re-read everything now. You rarely need it, since changes show up by themselves.
- **Choose Folder:** map just one folder instead of your whole home folder. On Windows, **Use My Whole User Folder**
  goes back.
- **Show:** hidden files, your Library or AppData folder, the inside of build folders like `node_modules`
  (normally each is one planet), **Drives and iCloud Drive** (Mac), and the Applications universe.
- **Privacy Mode** and **Hide Names While Sharing Screen** (see below).
- **Low Power Mode** and **Save Battery When Unplugged.**
- **Clock and greeting:** show or hide them, and change their fonts.
- **Back to Beginning, Quit.**
- **Start with Windows** (Windows only). On a Mac, use Login Items instead (see Install).

## Battery

- **Pauses when hidden:** it stops drawing completely while the display sleeps or other windows cover the desktop.
- **Slower when idle:** it runs at 60 frames a second only while you're moving around, and 30 or fewer otherwise.
- **Unplugged:** with **Save Battery When Unplugged** on (the default), Low Power Mode switches on by itself
  whenever you're on battery or macOS Low Power Mode is on.
- **Low Power Mode:** turns off the glow, draws at standard resolution, drops to 8 frames a second when nothing is
  happening, and stops the screensaver-style drifting.

## Privacy

- **What it reads:** file and folder names, sizes, dates and tags. On a Mac, search also asks Spotlight (the search
  index macOS already keeps), and previews come from Quick Look, the same way Finder gets them. File Universe never
  opens your files itself and makes no network connections. Files only leave your computer when you use **Share** or
  **AirDrop** yourself.
- **What it stores:** your wormholes, settings and recently opened items, on your own computer.
- **Privacy Mode:** hides every file name on screen: labels, the side panel, the path and your name in the greeting.
- **While sharing your screen (Mac):** Privacy Mode turns on by itself when it notices you're sharing or recording:
  Zoom screen sharing, OBS, Loom, the macOS screenshot and recording tool, or someone screen-sharing into your Mac.
  macOS has no official way to detect this, so it can miss others (Google Meet in a browser, Teams, FaceTime).
  Turn Privacy Mode on yourself for those.

## Accessibility

- **Keyboard:** the arrow keys move between items and Enter goes there, so you can do everything without a mouse.
- **Screen readers:** VoiceOver and other screen readers announce where you are, and a list of the current
  folder's contents is always available to them.
- **Reduce Motion:** with Reduce Motion on (macOS Accessibility settings), the Big Bang and wormhole tunnel are
  skipped, and so is the drifting.

## Removing it

- **Mac:** quit from the ✦ menu and delete `FileUniverse.app`. To clear its settings too, run
  `defaults delete local.fileuniverse` and delete `~/Library/WebKit/local.fileuniverse`.
- **Windows:** untick **Start with Windows**, quit from the tray, and delete the folder you unzipped.
  Its settings are in `%APPDATA%\File Universe`.

It never changes anything else on your computer, apart from the file actions you make yourself.

## For developers

| Path | What it is |
|---|---|
| `FileUniverse.swift` | The Mac app: desktop-level window, file tree and live updates, file actions, battery and privacy |
| `web/universe.html` | The universe itself (Three.js), shared by both apps. Open it in a browser to try it with made-up files |
| `web/desktop.css` | Styling for the panels and menus |
| `web/universe-lib.js` | Three.js, bundled so it works offline |
| `windows/` | The Windows app (Electron): `main.js`, `scan.js` (file tree), `preload.js` |
| `tests/check.mjs` | Loads the page in a headless browser, drives it, and fails on any error |
| `tests/MacTests.swift` | Tests the Mac file tree, live updates and file actions in a scratch folder |

Run the checks:

```sh
cd tests && npm install && npm run check   # the page (needs Node; downloads a headless browser the first time if needed)
tests/mac-tests.sh                         # the Mac app's file handling
```

`./build.sh` runs the page check before every build once `tests/node_modules` exists. Set `SKIP_CHECK=1` to skip it.

## Known limits

- **Main display only.**
- **Windows has had less testing:** it's built and checked on a Mac (in Electron) but hasn't been run on a
  Windows PC yet. Please open an issue if something's off.
- **Windows doesn't have these yet:** searching inside files, tags, Get Info details and previews, Open With,
  Compress, Share, AirDrop, and drives as universes. Name search with filters, Get Info basics and List view work.
- **Windows file actions:** deleting goes to the Recycle Bin and can't be undone from inside the app; restore from
  the Recycle Bin instead. Copy and paste work within File Universe, but not into File Explorer. There's no Quick Look.
- **Covers desktop icons:** while it runs it covers your normal desktop icons. Quit from the ✦ menu and they're back.

## Credits

Built with [Three.js](https://threejs.org) (MIT License). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
