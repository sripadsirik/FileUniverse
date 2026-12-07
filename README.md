# File Universe

A live wallpaper for your Mac that turns your files into a multiverse you can fly through.
By default it maps your entire home folder (up to 150,000 items).

- **You** (your home folder) sit at the top: a home star in the void, with your loose files orbiting it.
- **Each folder inside it** (Desktop, Documents, Pictures…) is its own **universe**: a cloud of galaxies glowing in
  its own colour. Click one to step inside.
- **Folders inside a universe** are **galaxies**, each with a supermassive black hole at its core holding that folder's loose files.
  - **Colour = what's mostly in it:** photos blue, code violet, videos and slides pink, music gold, spreadsheets teal, documents white-gold.
  - **Shape = how it's organised:** lots of subfolders make a spiral (more arms for more), huge folders a barred or grand-design spiral,
    only files an elliptical (or a dwarf if it's small), a few big subfolders a Sombrero or lenticular, a messy mix of everything
    an irregular or starburst galaxy, and some become ring galaxies.
- **Folders inside a galaxy** are **star systems** along its arms. The star shows the folder's size:
  red dwarfs are small, then orange, yellow, white, up to blue giants for huge folders, with the odd red giant and white dwarf.
- **Nebulas show where your disk space goes:** the galaxies holding the most data in each universe have one glowing beside them.
  Emission clouds, reflection nebulae, planetary shells and supernova remnants mark up to four large folders. Hover for their share of scanned bytes. Click for a size-ranked breakdown.
- **Wormholes are your shortcuts:** open **New Wormhole…** in the menu, right-click a destination, or use **+** in the bottom dock. Search for a destination, choose a name and color, and assign a key from 1–9. Right-click a dock shortcut to edit it. They sit in the dock at the bottom; click one
  (or press 1–9) and you fly straight there, from anywhere in the multiverse.
- **Deeper folders** are **ringed gas giants**, and their files are moons. It keeps going as deep as your folders do.
- **Every file is a planet**, and the type of world matches the type of file:
  ocean worlds (photos), desert worlds (PDFs), ice worlds (docs), lava worlds (slides),
  jungle worlds (spreadsheets), crystal worlds (code), nebula giants (video),
  golden giants (audio) and rock moons (everything else).
- The path at the top left (Sripapa › Documents › …) is clickable, so you can jump straight back up.

Skipped so it stays fast: hidden files, `~/Library`, `~/Applications`, and machine-made folders
like `node_modules`, `build` and `venv` (each of those shows up as a single planet).

## Build it (free)

1. Open Terminal and `cd` into this folder.
2. Run `./build.sh`
   - The first time, macOS may ask to install the free Command Line Tools. Click Install, then run `./build.sh` again.
3. Run `open FileUniverse.app`
4. macOS will ask if File Universe can see your Desktop, Documents and Downloads. Click **Allow** each time.
   The first scan of a big home folder can take a little while.

## Using it

Click your home sun to start the Big Bang. Back to Beginning returns to the sun and waits for your next click. The upper-left clock follows local time and greets you by name. Click the time or choose Clock Appearance to select fonts independently. Move the pointer to browse.

| Do this | What happens |
|---|---|
| Click something | Flies you there and follows it |
| Double-click | Opens the file, or opens the folder in Finder |
| Right-click (two-finger click) | Menu: Go inside · Open · Show in enclosing folder · Copy path · Make a wormhole |
| 1 – 9, or the dock at the bottom | Travel through one of your wormholes |
| Name tags of galaxies and stars | Click them too. Inside a galaxy, the other galaxies wait as tags at the edge of the screen |
| Drag | Look around |
| Two-finger scroll | Pan |
| Pinch (or ⌘ + scroll) | Zoom. Keep pinching out at the edge to go up a level |
| Esc, or click empty space | Up one level |
| Double-click empty space, H, or ⌂ | Back to Beginning (waits at your home sun) |
| / or ⌘F (or ✦ → Search…) | Search everything. Enter flies there, ⌘Enter opens it |
| Contents panel on the right | Everything inside the folder you're looking at. Click to fly, double-click to open |
| W A S D, Q E | Fly freely. Hold Shift to go faster |
| Leave it alone for 20 s | The camera visits different locations. Move the pointer to take control |

To keep your fan quiet it draws at 30 frames a second when idle, 20 when you're in another app,
60 only while you're moving around, and stops completely when the display sleeps or it's covered.

The **✦** in the menu bar has Refresh, Choose Folder… (to map just one folder instead), Show Clock and Greeting, Low Power Mode and Quit.
It also rescans every 5 minutes, so new files show up as new planets.

While it's running it covers your normal desktop icons. Quit from ✦ and they're back.
The scan reads names, file sizes, and modification dates. Rename and Move in the inspector change the actual file or folder. Search includes installed apps, and an empty search shows pins and recently opened items.

## Start it when you log in

System Settings → General → Login Items → **+** → pick `FileUniverse.app`.
(Move the app into your Applications folder first.)

## Files

- `FileUniverse.swift`: the Mac app. It makes the desktop-level window, scans the folder and opens files.
- `web/universe.html`: the universe itself (Three.js). Open it in a browser to preview with made-up data.
- `web/universe-lib.js`: Three.js bundled so it works offline.

## Limits for now

- Up to 150,000 items and 16 folders deep. If you have more, it keeps the ones nearest the top.
- Only the few thousand worlds closest to you are drawn at once, so it stays smooth.
- Main display only.

## Windows

There's a Windows version too (`windows/` has its source). It's the same universe in an Electron shell.
From `windows/`, install dependencies with `npm install`, then run `npm start` or `npm run package` to build the Windows app.
