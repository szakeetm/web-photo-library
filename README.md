# Web Photo Library

A self-hosted, Apple Photos–style photo library. A Mac serves **read-only** folders of photos and
videos (Google Photos Takeout exports, Apple Photos libraries, cloud folders) to a web app that
works on desktop and as an iPhone Home Screen app, reached privately over
[Tailscale](https://tailscale.com).

## Screenshots

| Desktop | iPhone |
|---|---|
| ![Library timeline on desktop](docs/screenshots/desktop-library.jpg) | ![Library timeline on iPhone](docs/screenshots/mobile-library.jpg) |
| ![Photo editor on desktop](docs/screenshots/desktop-editor.jpg) | ![Photo editor on iPhone](docs/screenshots/mobile-editor.jpg) |
| ![Filter and sort menu on desktop](docs/screenshots/desktop-filter.jpg) | ![Filter and sort menu on iPhone](docs/screenshots/mobile-filter.jpg) |
| ![Photo viewer on desktop](docs/screenshots/desktop-viewer.jpg) | ![Photo viewer on iPhone](docs/screenshots/mobile-viewer.jpg) |
| ![Trimming a video on desktop](docs/screenshots/desktop-trim.jpg) | ![Trimming a video on iPhone](docs/screenshots/mobile-trim.jpg) |
| ![Albums and collections on desktop](docs/screenshots/desktop-albums.jpg) | ![Albums on iPhone](docs/screenshots/mobile-albums.jpg) |
| ![Exporting the library: originals and edits, XMP sidecars, by month](docs/screenshots/desktop-export.jpg) | ![Exporting an album on iPhone](docs/screenshots/mobile-export.jpg) |
| ![Exporting a selection on desktop](docs/screenshots/desktop-download.jpg) | ![Selecting photos by dragging a finger on iPhone](docs/screenshots/mobile-select.jpg) |
| ![Adjust Date & Time for a selection on desktop](docs/screenshots/desktop-date.jpg) | ![Adjust Date & Time on iPhone](docs/screenshots/mobile-date.jpg) |
| ![Search on desktop: matching places, albums and folders while typing](docs/screenshots/desktop-search.jpg) | ![The info sheet, swiped up on iPhone](docs/screenshots/mobile-info.jpg) |
| ![Duplicates on desktop](docs/screenshots/desktop-duplicates.jpg) | ![Folders on iPhone](docs/screenshots/mobile-folder.jpg) |
| ![People on desktop](docs/screenshots/desktop-people.jpg) | ![People on iPhone](docs/screenshots/mobile-people.jpg) |
| ![The people in a photo, in the info panel](docs/screenshots/desktop-viewer-people.jpg) | ![Places by country and city on iPhone](docs/screenshots/mobile-places-list.jpg) |
| ![Photos on a map on desktop](docs/screenshots/desktop-places.jpg) | ![Photos on a map on iPhone](docs/screenshots/mobile-places.jpg) |
| ![Uploading by drag and drop on desktop](docs/screenshots/desktop-upload.jpg) |  |
| ![Folders on desktop](docs/screenshots/desktop-folders.jpg) |  |

The screenshots use the stock-photo demo library in [`demo/`](demo/) (the people are NASA astronauts,
from public-domain NASA photos; [credits](docs/screenshots/CREDITS.md)). Desktop shots come from
`demo/take-screenshots.sh`; iPhone shots from the Home Screen app in the iOS Simulator (the phone
editor shot is older: the Simulator has no WebGPU).

## Features

### Library

- **Read-only sources.** Folders on the Mac, Apple Photos libraries (originals read in place, edits
  as Photos renders them, albums imported) and any rclone remote such as pCloud (originals fetched
  when needed, into a size-limited cache). Files are never written; thumbnails, previews and the
  database live in a separate, movable data location. A photo in several sources shows once.
- **Stays up to date.** Local folders and Photos libraries can be watched and scanned as soon as
  they change; any source can also refresh on a schedule (5 minutes to weekly) or by hand.
- **Google Takeout aware.** Dates, places, descriptions, favourites and archived state come from
  the JSON sidecars (with all their naming quirks), then EXIF, then the file date. Takeout album
  folders become albums in one click.
- **Photos-like browsing.** A month timeline in each photo's local time, pinch or ⌘-scroll to change
  density, jump to any month, a full-screen viewer with swipe and zoom (the full-resolution original
  loads in the background), and an info panel with a map. On desktop, selection and the keyboard work
  like Photos on the Mac (press `?` for the shortcuts); on the iPhone, long-press or drag to select
  and swipe up for info.
- **Albums, favourites and Archive.** Archived photos leave the Library but stay in albums, folders
  and search.
- **Filter and sort** any grid: Favourites, Photos, Videos, Live Photos, Edited, Screenshots,
  Selfies, Portraits, HDR; newest, oldest or recently added, and videos longest or largest first.
  The desktop sidebar lists videos by codec and resolution, and Live Photos by kind.
- **Search** file names, folders, descriptions, albums, people, places and **text in photos** (OCR
  built into macOS). While you type, matching people, places, albums and folders are suggested.
- **People.** Faces are found and recognised on the Mac (Apple Vision and a FaceNet model on the
  Neural Engine) and grouped automatically. Name, merge, remove a wrong face, choose a cover, hide.
- **Places.** Place names worked out offline from a bundled [GeoNames](https://www.geonames.org)
  table (CC BY 4.0). A map with photo pins or a heatmap, and a list by country and city. Map tiles
  from [OpenFreeMap](https://openfreemap.org) by default, kept for offline use.
- **Duplicates.** Re-saved, resized or converted copies of a photo are found; keep one and it gets
  the others' albums and favourite.

### Photos and videos

- **Videos.** Play as-is when the browser can, or as an HEVC preview made with ffmpeg. Trim (kept in
  the database, or saved as a new file without re-encoding) and rotate by quarter turns.
- **Live Photos.** Play on press. They are sorted into People & animals, Scenes and Objects, so the
  static ones can be kept as stills in one go (the movie is left out of exports, never deleted).
- **HDR.** Gain-map (Apple and ISO 21496-1), PQ and HLG photos and videos stay HDR in thumbnails,
  previews, the editor and exports. A filter, a collection and the info panel mark them.
- **Non-destructive editor.** Light, colour, tone curve, sharpness, vignette, crop, straighten,
  rotate, flip, Auto, undo/redo, hold to compare and Revert to Original; Photos-style on the iPhone,
  Lightroom-style panels with a histogram on desktop. One shader (`shaders/edit.wgsl`) runs in the
  browser (WebGPU) and on the Mac (Metal), so the preview is exactly what gets saved.
- **Adjust Date & Time** for one photo or many: shift them, set one time, or change the time zone.
  Kept in the database and written into exported copies. Every time in the app names its time zone.
- **Export** a photo, a selection, albums or the whole library: originals, edits or both, Live Photo
  movies, Google JSON or XMP sidecars, in one folder, per album or by month, as a ZIP or into a
  folder on the Mac. Lossless where possible; HEIC, PNG or RAW can be saved as JPEG, keeping HDR. On
  the iPhone, files go through the share sheet.

### Server and devices

- **Uploads** from the iPhone photo picker or by drag and drop on desktop, into a separate uploads
  folder, de-duplicated by content.
- **Trash.** Deleted uploads wait in Trash until you empty it; photos from other sources are only
  hidden, their files never touched. Restore brings back albums, favourites and edits.
- **Works offline.** The catalog lives on the device and syncs in small deltas; viewed photos are
  cached, and albums or folders can be downloaded. Search answers from the device at once (text in
  photos included), then adds what only the server knows. Maps
  already looked at and photo details open the same way. Favourites, archiving, rotating, deleting
  and album changes are kept on the device until the server confirms them. After a deploy the app offers to update.
- **Local mode.** In a browser on the server's Mac nothing is cached, originals are read directly
  and items can be revealed in the Finder.
- **Big libraries.** Built for ~100k photos: incremental sync, the photo list read in one piece at launch, only visible thumbnails drawn,
  resumable scans, and background work pauses while you browse.
- **Backup** of the database and uploads to any rclone destination, daily by default and verified
  after each run ([format](docs/backup-format.md)).
- **Configured in the browser** (Settings: this device, photo sources, server) and **installable**
  to the iPhone Home Screen or the Dock.

## Requirements

- A Mac with Apple Silicon (macOS 15+), Swift 6 (Xcode or Command Line Tools) and Node 22+.
- For editing: a browser with WebGPU (Safari on iOS / macOS 26, current Chrome).
- For people: the face model, built once (below).
- Optional: ffmpeg (`brew install ffmpeg`) for videos browsers can't play; Tailscale for remote access.

## Run it

```sh
cd web && npm install && npm run build && cd ..
cd server && swift build -c release && .build/release/PhotoServer   # serves web/build on 127.0.0.1:8787
```

Open <http://127.0.0.1:8787> and choose your library folder in **Settings**. For folders in
Documents, Desktop or on an external drive, give the server (or your terminal) **Full Disk Access**.

**As a Mac app:** `scripts/build-app.sh --install` builds `~/Applications/PhotoServer.app`, a menu
bar app that runs the server and opens your photos (Open Photos, Start at Login, Show Log, Quit).
Data stays in `~/Library/Application Support/PhotoServer`. Full Disk Access granted to an ad-hoc
signed app resets on each rebuild; set `SIGN_IDENTITY` to keep it.

**Face model (once):** `tools/face-model/make.sh` (needs `uv`; ~1 GB of downloads, ~2 min) converts
[facenet-pytorch](https://github.com/timesler/facenet-pytorch)'s FaceNet to Core ML and installs it
in the data location. Then run **Settings → Server → Photo analysis → Find faces**.

**From your iPhone:** `tailscale serve --bg 8787` publishes the server inside your tailnet over
HTTPS. Open `https://<your-mac>.<your-tailnet>.ts.net` and use Share → **Add to Home Screen**. Set
your Tailscale login under Settings → Server → Access & map so only you get in. The server only
answers to its own names (`localhost`, `*.ts.net`, or `PHOTOSERVER_ALLOWED_HOSTS`) and only accepts
changes from its own page.

## Develop

```sh
scripts/test-server.sh        # server tests
cd web && npm test            # web unit tests
cd web && npm run dev         # Vite dev server, proxies /api to 127.0.0.1:8787
scripts/gen-shaders.sh        # after editing shaders/edit.wgsl (needs naga)
scripts/deploy.sh [ref]       # build and test a git ref in deployed/, then restart the server on 8787 with it
demo/take-screenshots.sh      # README screenshots from the demo library
tools/geonames/build.sh       # refresh the offline place table
PHOTOSERVER_HOME=/tmp/ps2 PORT=8799 WEB_ROOT=/tmp/web2 server/.build/release/PhotoServer   # second instance
```

`shaders/edit.wgsl` is the only implementation of the edit maths. Its Metal translation is committed
(a test fails when it is stale), and both sides render the `shaders/fixtures` recipes against the
same golden images, within 1/255 (`UPDATE_GOLDENS=1 scripts/test-server.sh --filter EditRender`
after an intended change).

The web app's types for the server's responses (`web/src/lib/api.ts`) are checked against samples the
server's tests write (`web/src/lib/contract.fixture.ts`; a test fails when they are stale). After an
intended change: `UPDATE_CONTRACT=1 scripts/test-server.sh --filter Contract`, then `npm run check`. A new
database table with an `assetId` has to say in `AssetTables` what happens to its rows when a file is
rewritten; a test names one that doesn't.

| | |
|---|---|
| `server/` | Swift package: `PhotoCore` (indexing, database, jobs, sources, exports, backup), `PhotoAPI` (HTTP routes), `PhotoServer` (executable) |
| `web/` | SvelteKit app (also the iPhone Home Screen app) |
| `mac/` | the menu bar app (`scripts/build-app.sh`) |
| `shaders/` | `edit.wgsl` and its golden fixtures |
| `scripts/` | deploy, app bundle, tests, shader generation, icons |
| `tools/` | helpers outside the server ([tools/README.md](tools/README.md)) |
| `demo/` | the demo library and the screenshot script |
| `docs/` | backup format; `docs/superpowers/` holds the original design spec and plans |
