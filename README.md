# Swell

<img align="right" src="examples/gui/torrent/assets/AppIcon.png" alt="Swell app icon" width="112" height="112">

Swell is a native BitTorrent client for macOS, built with SwiftUI and Nim.
Choose which files to download, start watching media while it downloads
and move transfers between drives. Follow a torrent in the sidebar or
compare the whole library in the table. Live charts, piece maps and peer
details show where a transfer is making progress or slowing down.

[Download for macOS](https://github.com/gabearro/Swell/releases/latest) ·
[Rolling preview](https://github.com/gabearro/Swell/releases/tag/preview) ·
[Build from source](#build-and-run) · [Keyboard shortcuts](#navigate-the-mac-app) ·
[Transfer settings](#limits-sources-and-background-operation) ·
[DHT search](#find-torrents-and-control-the-library) ·
[Connections](#connections-and-resource-use) · [Web UI and API](REMOTE_CONTROL.md) ·
[Engine](https://github.com/gabearro/cps-bittorrent)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/overview-dark.png">
  <img src="docs/screenshots/overview-light.png" alt="Swell showing an Ubuntu download at 63.7%, a two-minute rate chart and eight transfers in the sidebar.">
</picture>

*The screenshots use one example library. Ubuntu is receiving 16.5 MiB/s
and sending 2.5 MiB/s. The status bar totals all eight transfers.*

[Add a torrent](#first-transfer) · [Commands](#find-a-command) ·
[Smart collections](#save-a-smart-collection) ·
[Drives](#prepare-a-drive-or-check-the-library) · [Pieces](#monitor-organize-and-play) ·
[Seeding](#check-seeding-demand) · [Activity](#activity-history) · [Menu bar](#use-the-menu-bar) ·
[Peers](#peer-and-tracker-controls)

## Install the Mac app

Swell runs on Apple silicon Macs with macOS 14 or later. Download the
[latest numbered release](https://github.com/gabearro/Swell/releases/latest)
or try the [rolling preview](https://github.com/gabearro/Swell/releases/tag/preview).
Every successful `master` build replaces the preview. Numbered releases
keep their original ZIP and checksum.

1. Download `Swell-macOS-arm64.zip` and `Swell-macOS-arm64.zip.sha256`
   from the same release.
2. In the folder containing both files, run
   `shasum -a 256 -c Swell-macOS-arm64.zip.sha256`. Check for `OK`.
3. Unzip the archive and move `Swell.app` to Applications.

The app includes OpenSSL and needs no separate compiler or Homebrew
installation. It is **ad hoc signed** and has no Apple Developer ID
signature or notarization. macOS may block it on first launch.

### Keeping Swell up to date

Both downloads use the rolling preview for automatic updates. To stay
on numbered releases, turn off automatic checks and download new versions
from the [releases page](https://github.com/gabearro/Swell/releases/latest).

Choose **Swell → Check for Updates…** to check the rolling preview now.
In **Settings → General → Software Update**, you can see the build and
commit, disable automatic checks or keep checks on and download manually.
By default, Swell checks GitHub daily, downloads new previews in the
background and installs them when you quit. You can also install and
relaunch from the update dialog. Closing the window may leave Swell running.

After an ad hoc update, macOS may ask again for access to Downloads or
an external drive. Swell reopens the original `.torrent` files when
resuming transfers. If the sidebar stays on **Opening torrent**, check
for a permission prompt or review Swell in **System Settings → Privacy &
Security → Files & Folders**. This can happen even when all downloaded
content is on an external SSD.

Install this preview manually once if your current copy lacks the update
command. Local development builds show **View GitHub Releases…** instead
and leave your locally built app in place.

Swell uses [Sparkle](https://sparkle-project.org/) to verify the signed
[update feed](https://github.com/gabearro/Swell/releases/download/preview/appcast.xml)
and the ZIP with a public key embedded in the installed app. It requires a
matching bundle ID and checks the archive signature before extraction.
The initial download still needs the checks above. Updates contact GitHub
separately from torrent traffic. Sparkle system profiling is off.

### Upgrading from CpsTorrent

**Quit CpsTorrent with ⌘Q before opening Swell.** Closing the window can
leave transfers running. The two builds share the same library, so run
only one at a time.

Swell keeps the bundle identifier `dev.cps.cpstorrent` and the existing
`~/Library/Application Support/CpsTorrent/` folder. Your settings, transfer
list, resume data and download locations carry over without moving files
or adding the torrents again. If you use a Dock shortcut, point it to
`Swell.app`.

## First transfer

Press **⌘N** to review a torrent file or magnet link. Choose the files
and destination in the Add sheet. To use an external SSD, select a folder
on that volume. To change the destination of an existing transfer, use
the folder controls in **Overview**. See [Manage transfers](#manage-transfers)
for moving data and locating an existing copy.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/add-dark.png">
  <img src="docs/screenshots/add-light.png" alt="Review Torrent showing a DHT estimate of 832 peers and all 11 Sintel files selected for download to Media SSD.">
</picture>

The **Swarm** estimate can change as replies arrive. You can choose files
and add the transfer while Swell checks the swarm.

If you add a single torrent that already exists, choose **Show Existing**
or **Resume**. Once Swell verifies the metadata, you can also choose
**Use Existing Files…**. For a public torrent, review any new tracker
hosts before merging them. Announcing shares your IP address and the
torrent's info hash with those hosts. Private torrents keep their trackers.

A new library uses these defaults. Existing libraries keep their settings.

| Setting | Initial value |
| --- | --- |
| Download folder | `~/Downloads` |
| Active downloads | Four at once. Seeding and completed selections do not take download slots. |
| Peer limit | Up to 100 per transfer, subject to the shared connection budget |
| Transfer limits | No speed caps. A configured limit initially uses 100% of the value you enter. |
| Peer traffic | TCP and uTP on port 6881, incoming connections and automatic port mapping enabled |
| Discovery | DHT, peer exchange, local discovery and hole punching enabled for eligible public transfers |
| Security | Prefer encrypted peer connections, allow plaintext fallback |
| Scheduling | Automatic upload slots, optimistic verification, block racing, stalled download yielding and last-seed protection enabled |
| Optional services | Activity recording, DHT indexing, background swarm checks, tracker exchange, share mode, super seeding and remote control off |

The app can create, inspect and transfer v1, v2 and hybrid torrents. It
also supports watched folders, HTTPS feeds, bandwidth schedules, tags,
per-file priorities and seeding goals. **Help → Swell Help** opens
the built-in guide. The [CPS BitTorrent library](https://github.com/gabearro/cps-bittorrent)
has its own defaults and developer API.

## Requirements

For a source build, use a Mac with Swift 6 from Xcode or Command Line
Tools, Git and the current stable Nim toolchain with Nimble. CI follows
stable Nim. The clean-install commands below were tested with Nim 2.4.4
and Nimble 0.28.1. Older versions of Nimble can fail on revision pins.

For a standard Apple silicon development build, install OpenSSL 3 with
`brew install openssl@3`. The default library path is
`/opt/homebrew/opt/openssl@3/lib`. For a self-contained build, use
the [release steps](#build-a-distributable-zip). Tests also use Python 3.

Keep the [compiler settings](nim.cfg) for Atomic ARC, threads and
`useMalloc`. The Swift and Nim sides exchange data across threads.

## Install dependencies

```sh
git clone https://github.com/gabearro/Swell.git
cd Swell
nimble install -d -y
nimble setup -y
```

The [lock file](nimble.lock) pins the runtime, TLS, QUIC, HTTP, BitTorrent
and native GUI libraries by Git revision. Setup writes their paths to
`nimble.paths` on this machine. Repeat both commands after the lock
file changes.

For joint development, [config.nims](config.nims) prefers any source
trees it finds in adjacent `cps-runtime`, `cps-tls`, `cps-http`, `cps-bittorrent`
and `cps-native-gui` directories. For a build matching CI, use a parent
directory without those checkouts and leave `GUI_CLI` unset.

Swell 1.2.5 pins CPS BitTorrent 1.2.1. This engine keeps peer discovery
open for stalled downloads in standby and supplies the live seeding
measurements in Overview.

## Build and run

From the repository root after installing dependencies, run

```sh
scripts/build_macos.sh
tests/gui/check_bundle.sh
open out/Swell.app
```

The script generates fresh Swift sources, compiles the Nim bridge and
signs the bundle. Rebuilding replaces the bundle atomically. A running
copy keeps its existing code until you quit and reopen it.

- Set `CPS_TORRENT_OUTPUT_DIR` to choose another output directory. Pass
  the resulting app path to `tests/gui/check_bundle.sh`.
- Set `CPS_WEBTORRENT=0` to build without WebTorrent. Normal builds include
  the Nim WebRTC data channel implementation from CPS HTTP. This uses the
  existing OpenSSL 3 dependency for DTLS. No browser or Node runtime is needed.
- Set `CPS_SIGN_IDENTITY` to sign both the bridge and app with a configured
  code signing identity. By default, signing is ad hoc. A network monitor
  may treat a new ad hoc build as a different app.
- To regenerate [AppIcon.icns](examples/gui/torrent/assets/AppIcon.icns)
  after editing the [master image](examples/gui/torrent/assets/AppIcon.png),
  run `scripts/build_icon.sh`.

For an Xcode project, use the app's generator script to preserve the
bundle identifier. Use a fresh output directory so custom Swift files
are copied again.

```sh
work=$(mktemp -d)
bash scripts/generate_app.sh "$work" "$work/generated" --configuration Release
open "$work/generated/Swell/Swell.xcodeproj"
```

## Build a distributable ZIP

Run these commands from a clean checkout after [installing dependencies](#install-dependencies).
The OpenSSL build downloads a pinned source archive, verifies its SHA-256
checksum and builds static libraries for the Mac's architecture.

```sh
work=$(mktemp -d)
export CPS_OPENSSL_STATIC_DIR="$work/openssl"
export CPS_TORRENT_OUTPUT_DIR="$PWD/out/preview"
scripts/build_openssl.sh "$CPS_OPENSSL_STATIC_DIR"
scripts/build_macos.sh
scripts/package_macos.sh
```

The packaging script extracts the ZIP, checks the signature, deployment
target, linked libraries, file handlers and icons, then runs the quit tests
with a disposable library. On Apple silicon, the commands above produce
`Swell.app`, `Swell-macOS-arm64.zip` and `Swell-macOS-arm64.zip.sha256`
in `out/preview/`. The [CI workflow](.github/workflows/ci.yml) updates
the GitHub prerelease after a successful push build on `master`.
Pull requests produce a downloadable Actions artifact.

The official workflow also downloads a [pinned Sparkle build](scripts/fetch_sparkle.sh)
and links it into the app. It uses the CI run number for `CFBundleVersion`.
Only the release job receives the `SWELL_SPARKLE_PRIVATE_KEY` Actions secret.
It signs the tested ZIP and generates `appcast.xml`. Before announcing a
build, it downloads the uploaded files again and [checks both signatures](scripts/verify_preview.swift)
against the [public key](scripts/sparkle_public_key.txt). A missing or
mismatched key stops publication. Losing the signing key would require
users to install a new trusted build manually.

## Navigate the Mac app

The default **Torrent Sidebar** shows a transfer’s name, progress strip,
status and speed together. Filter the list by name, hash, status or tag.
Live speeds and peer counts use the same sample as **Peers**. The totals
include peers hidden by a filter and any HTTP seed traffic, which has no
peer row. Rates use unrounded values, so adding rounded labels can give
a slightly different total.
Open **Actions** (the ellipsis beside Pause or Resume) for the current
selection. Drag the divider to resize the sidebar or hide it to give the
selected torrent the full window. Click the gear to reopen Settings, or
use the arrow beside it to go directly to a pane. With Settings open,
press **⌘F** and type a feature such as “last seed”, “backup” or “proxy”.
Searching for a BEP number such as “BEP 28” scrolls to the matching
BitTorrent section.
Use **↑** and **↓** to browse the matching panes and **Return** to open one.
Settings remembers the last pane. You can edit several panes before
pressing **⌘S** or **⌘Return** to save. A dot marks each pane with pending
edits. **Cancel** discards those edits. General and Library preferences
apply immediately.

**View → Layout → Transfer Table** opens a sortable table for comparing
transfers. Choose **View → Layout → Torrent Sidebar** to return. Both use
the same filters and selection. **View → Filter and Sort → Compact Rows**
fits more transfers in the same window. Layout and density are saved locally.
The sidebar remembers **Sort By** and **Reverse Order** across launches.
The **Peers** table remembers its own column and direction across torrents
and launches. If the window is too narrow to show the sorted column,
hover over its grouped header to check the active sort.

Use **Back** and **Forward** in the toolbar or the View menu to revisit
transfers and detail tabs. Each window remembers up to 100 stops, including
the filter, tag and search at each stop. A new destination after Back clears
the forward path. Removed transfers are skipped. If a transfer no longer
matches a saved filter, Swell relaxes that filter so you can still see it.
Sorting and live speed changes don't add stops.

| Task | Shortcut |
| --- | --- |
| Add a torrent or magnet | ⌘N |
| Filter the local transfer list | ⌘F |
| Open the command palette | ⌘K |
| Preview the selected file in Files | Space |
| Undo a reversible edit in the library | ⌘Z |
| Search for torrents | ⇧⌘F |
| Open Overview, Files, Peers, Trackers or Pieces | ⌘1 through ⌘5 |
| Go Back or Forward | ⌘[ or ⌘] |
| Toggle sidebar | ⌃⌘S |
| Show or hide details in Transfer Table | ⌘I |
| Expand or restore details in Transfer Table | ⇧⌘I |
| Review removal of one transfer | ⌘⌫ |
| Open Settings | ⌘, |
| Search the offline Swell Help guide | ⌘? |

The toolbar, **Transfer** menu and row context menu share selection actions.
In a small window, hide the sidebar to inspect a large file list or piece map.
Use the chart button in a short Pieces pane to see the counts and color key.
The status bar opens drive and network summaries.

**Undo** can restore a removed library entry, a change to file or transfer
priorities, or a queue move. The **Transfer** menu names the next edit you
can undo. History lasts for this session and holds up to 32 edits within
16 MiB. Removing a transfer keeps its downloaded files.

### Find a command

Press **⌘K** and type the name of a transfer, tab, command or setting.
Use **↑** and **↓** to select a result and press **Return** to open it.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/commands-dark.png">
  <img src="docs/screenshots/commands-light.png" alt="The command palette over the library, with Add Torrent selected and shortcuts to search, Activity and the transfer tabs.">
</picture>

### Save a smart collection

Choose **Settings → Library → New Smart Collection…** to create a
collection without changing the current filter. Use **View → Filter and
Sort → Smart Collections** to display the matching transfers.
Match any or all rules for status, traffic, observed copies, folder, ratio
and time since the last data transfer. Unknown observations have their own
filters. Editing a collection leaves the transfers in place.

If you haven't saved collections yet, **Transferring**, **Quiet Downloads**
and **No Other Seeds Seen** are ready to use. Quiet downloads have no
current traffic in either direction. The last collection shows seeding
transfers where peers have reported availability but no other complete copy
is visible. You can rename, edit or delete all three. Deleting the last
collection leaves the list empty.

The example below finds three torrents on Media SSD that are actively
seeding and have fewer than four other complete copies among connected peers.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/collection-dark.png">
  <img src="docs/screenshots/collection-light.png" alt="The Seeds to keep smart collection matches three transfers by seeding status, upload activity, available copies and folder.">
</picture>

## Manage transfers

The standalone macOS build supports Finder's **Open With** for `.torrent`
files and can receive magnet links. Each open presents an Add sheet to
confirm the destination. Additional opens wait for the current sheet to
close. Dropping onto the library uses the default destination. Multiple
files dropped together are saved in batches of up to 128. A slow Finder
item can arrive later without delaying other transfers.

In Finder's **Services** menu, use **Add Torrents to Swell…** for torrent
files, **Locate Existing Files in Swell…** for data on disk, or **Show
Transfer Status in Swell**. The app also provides five Shortcuts actions
for pausing or resuming all transfers, changing the bandwidth profile,
getting transfer status and reviewing a magnet. Review opens the Add sheet
so you can confirm the destination.

In **Settings → Downloads**, choose a default folder for new transfers or
open **Manage Drives…** for space, file checks and safe ejection. Use **Add Torrent**
to override it for one transfer. Each library entry keeps its
original folder. The app checks removable drives in the background and records
the volume UUID when the filesystem provides one, including for paused and
queued additions. If a drive disappears, reconnect the original. If macOS
mounts it under a new name, open the drive summary in the status bar and
choose **Reconnect Drive…** to review the matching volume. Swell checks
the files before changing the folders. Transfers waiting for that drive
can return to the queue. Manually paused rows stay paused. When no UUID is available
from the original drive, the client can only check the mount and path.
**Different drive** means another volume has the same name. **Check drive**
means macOS could not confirm a previously recorded identity. In either
case, reconnect the original drive or choose a new folder for the transfer.
If the initial drive check is interrupted, the transfer stays paused for
review on restart. The client blocks overlapping active download folders
within this app session. A single-file download is stored at
`<folder>/<name>/<name>`.
**Show in Finder** reveals the payload.

### Prepare a drive or check the library

Click the drive in the status bar to see how much space your transfers
still need. In this example, the eight transfers need another **10.82 GiB**,
leaving **629.18 GiB** of the **640.00 GiB** currently free on Media SSD.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/drives-dark.png">
  <img src="docs/screenshots/drives-light.png" alt="Download Drives showing Media SSD, estimated free space after downloads, safe ejection and library integrity checks.">
</picture>

Open the drive summary and choose **Prepare Drive for Ejection…** before
unplugging a drive. Swell pauses transfers on that drive, drains pending
work and saves the library. Wait for confirmation, then eject in Finder.
Those transfers stay paused when the drive returns.

Use **Check Inactive Transfers** to inspect files without interrupting
active transfers. **Pause and Check All…** leaves the checked transfers
paused for review. The report distinguishes missing and changed data and
checks known download folders for moved files. Select matching transfers
and use **Relink Selected…** to confirm where their files are now.

### Back up or restore the library

Use **Settings → Library → Backup and restore** to back up your library
or restore a saved copy. **File → Back Up Library…** creates the same
encrypted `.swellbackup` file.
Choose a passphrase of at least 12 characters and keep it somewhere safe.
Reconnect drives holding the original torrent files before starting.
The archive includes torrent metadata, magnets, file priorities, resume
data, settings, smart collections and groups. Copy the downloaded files
separately. Automatic import sources, proxy passwords, remote access keys
and local activity history stay on this Mac.

**File → Restore Library…** opens a review before replacing the library.
By default Swell keeps this Mac's networking and discovery preferences.
Choose **Quit and Restore** to finish saving the current session. On the
next launch Swell keeps a recovery copy and opens the restored transfers
paused. Check their locations and reconnect any drives before resuming.

### Change download folders

To change an existing transfer, right-click its row in either layout or open
**Overview → Change Download Folder…**. Select the **parent** folder and
check the proposed location. The client adds the torrent name for you.

- **Move Data** copies the torrent's files and partial pieces. It can use
  a filesystem clone on the same drive. Otherwise you need enough space
  for a second copy. The app checks the copy and saves the library before
  removing the originals. If the destination already exists, choose another
  parent or use the existing files.
- **Use Existing Folder** leaves the old files in place. Use this after a
  move in Finder or to switch drives when the old one is unavailable.
  Keep the original `.torrent` file and any hidden `.cps-parts-…` directory.

For longer moves the transfer list and Overview show copy and verification
progress separately from download progress. A batch stops the selected
writers together, then copies one transfer at a time. While one copy is
finishing, the next can start. If either drive reports coarse timestamps,
the app compares both copies byte for byte before removing any originals.
An interrupted comparison or a mismatch leaves the originals in place.
Active transfers recheck and resume. Paused transfers stay paused and
check available files without creating missing ones. File priorities and
the default folder for new downloads stay the same.

**Settings → Downloads** offers optional **Incomplete** and **Completed** folders.
Leaving either blank uses the default download folder for that step. The two
effective folders must differ. The app captures this choice when adding a
new transfer to the default destination, including automatic imports.
Existing transfers, custom destinations and read-only seeds keep their paths.
When all selected files verify, the client checks the destination drive,
moves the selection and updates the saved location before removing originals.
A failed move leaves a recovery message in Overview. Use **Change Download
Folder** to retry after fixing the destination.

### Open and verify a transfer

While **Opening torrent** appears, the app is reading local information.
Two sources can open concurrently. You can pause a pending start or
remove it before the read finishes. With **Pause All**, each entry switches
to Paused as soon as its own connections close.

In **Add Torrent**, select a `.torrent` file or paste a magnet link to
review the file list and estimated space needs. Swell checks its cache
and automatically requests missing magnet metadata. You can stop or retry
that lookup, or add the magnet immediately and choose files later.
**Start paused** saves your choices without starting a payload download.

The **Swarm** row estimates how many peers are seeding and downloading
before you add a transfer. Swell uses enabled DHT lookups and HTTP, HTTPS
or UDP tracker scrapes. Hover over the estimate for a source breakdown.
The row shows the largest complete report because the same peers can appear
in multiple sources. If DHT nodes only supply contacts, Swell can show a
lower bound without a seed count. Missing replies leave the estimate
unavailable. The file list and **Add** button work independently of the count.

Swarm checks disclose the torrent hash to the services queried and skip
known private torrents. A magnet's private flag may be unknown until its
metadata arrives. Retrieving missing metadata can also contact trackers
and peers before you add the transfer.

The Overview shows peer discovery and received metadata blocks separately
from file progress. The app caches verified information in its `Metadata`
directory so you can inspect files while paused and skip the metadata
exchange on resume.
The cache is verified against the magnet hash on every read. Removing a
magnet from the library also removes its cached metadata.

Magnet links can supply trackers (`tr`), web seeds (`ws`) or an exact
metadata source (`xs`). For a public HTTPS source, Swell requests the
`.torrent` during automatic preview or when you start the transfer. The source
server can see the request. Swell verifies the magnet hashes before using
the metadata and keeps only eligible tracker and web seed suggestions.
Manual tracker edits take precedence. If the source fails, Swell tries
peer discovery. Proxied sessions and known private torrents skip this lookup.

Use **Files** to search paths and choose **Download Only This File** from
a priority menu. The **All Files** menu changes every entry, including
files hidden by a search. You can apply the change before starting or
during a download. Skipped files stay untouched. Keep the hidden
`.cps-parts-…` folder with the torrent if you move it. It holds just the
skipped bytes needed to check and share the pieces that cross file
boundaries. Selecting those files later verifies and reuses those bytes.

Choose **Stream** for a rolling window of piece deadlines. The client
estimates when each peer can deliver the next block and can ask another
peer for a late block. With multiple streamed files it starts with the
first unfinished one in file order. **Sequential** simply requests pieces
in order. Both priorities survive a restart. In the built-in player a seek
moves the deadline window to the new playback position. Closing the player
restores the saved priorities. Only verified bytes reach the player.

The list percentage and ETA apply to selected files. The strip in the
sidebar or Progress column follows the pieces of the whole torrent from first to last.
Gaps show missing data. At narrow widths each column groups adjacent
pieces and the height of each color shows how much of that group it covers.
The **Files** tab counts verified bytes in each file, excluding padding. A single
file shows the latest percentage as soon as the tab opens. For large
multi-file transfers, **Updating…** may appear until the first detailed
sample arrives. A piece shared by two files contributes only its bytes
in each file.
The Overview also shows progress for the entire torrent. Each required
piece counts once. Seeding requires the whole torrent.

A paused piece map shows the last verified state. After
a clean stop, a one-use checkpoint in `Resume` allows unchanged files to
skip hashing. Missing, changed or uncertain files get checked again.
During a disk check the ring shows the proportion examined.
Pausing before the scan finishes keeps the previous verified snapshot.

On some external drives, including exFAT volumes that report coarse file
timestamps, a same-size edit can leave those timestamps unchanged. The
client verifies affected files on each start. Open **Overview → Transfer
diagnostics** to see how many pieces were reused and why a scan was needed.
On external drives that report no sparse file support, new files grow as
pieces arrive. A piece near the end can still allocate most of the file.
On case-insensitive volumes the client checks for conflicting file and folder
names, including Unicode variants, before it opens the payload. If a file
being written is replaced in Finder, the transfer stops. Choose **Recheck**
to verify the files before continuing.

The GUI and CLI enable optimistic piece verification with the current
BitTorrent engine. When two different peers return matching data for three
blocks of a piece, the client can check that piece in the background. The
**Pieces** tab shows accepted, pending, verified and rejected counts once this
happens. At most four pieces totalling 16 MiB can be pending per transfer.
Solid amber marks a pending check. The square turns teal once the full
piece hash and disk write succeed. A brief amber outline and a matching
tick in the Progress column make fast checks visible even when they finish
between screen updates. The most recent 128 checks started within two
seconds can show this outline. They already count as verified.
Purple marks partial pieces and red marks failures.
Green marks a standard check, including pieces found on disk. Both green
and teal pieces count toward completion and can be shared. Teal markers
survive a pause. Resuming or restarting begins a new run.

Switching rows in **Pieces** keeps the zoom and display mode. For most
running transfers, the grid opens with the last exact sample while the
client refreshes block requests and availability. On the first visit,
Swell preserves the grid while it prepares the availability colors and
combines incoming updates so the first frame can finish. Very large maps
load on demand. For transfers with more than 128 files, the inspector fetches the
file layout when you inspect a piece. You can jump to a piece before its
file names arrive.

A single source cannot provide agreement. Small pieces, limited peer
queues and files being streamed can also leave the amber count at zero.
Diagnostics show the sampling rate, extra requests and duplicate bytes.
The scheduler spends at most one sample request per 32 ordinary requests
and backs off when few samples help. It checks whether the extra replies
can arrive before completion. A group can start while requests are still
queued, then useful replies earn the next group.

## Monitor, organize and play

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/pieces-dark.png">
  <img src="docs/screenshots/pieces-light.png" alt="The Pieces tab showing 1,860 of 2,920 pieces verified, with active requests marked by dots in the grid.">
</picture>

- **Overview** graphs transfer rates, verification, disk reads and writes,
  active requests, peers and write pressure. Open diagnostics for the current
  reason a transfer is waiting, recent checks, tracker changes, port mapping
  and hole punching. The chart keeps up to 120 readings in memory. A late
  redraw preserves the readings collected in between. More than 2.5 seconds
  between samples leaves a gap. Choose **Sampling** in the event list to
  check for late network timers, missing samples or delayed updates.
  When Swell can identify a useful next step, the diagnosis offers an
  action such as changing the queue priority or checking the destination.
- Expand [**Seeding**](#check-seeding-demand) in **Overview** to see who is
  receiving data, who is waiting and what may be limiting uploads.
- **Pieces** switches between state, availability and outstanding requests.
  **Availability** counts copies reported by currently connected peers.
  Gray means no peer reports a copy, including when you have the piece
  yourself. The strongest blue marks the rarest available pieces. Lighter
  contrast marks more common pieces. If every available piece has the same
  count, they share one shade. Hover over a tile for the exact count.
  The scale changes with the swarm. Normal downloads favor partial work and
  rare pieces, so a group of scarce pieces can fill in together.
  Auto zoom enlarges small grids. Use **Next active**, jump to a one-based
  piece number or select a tile and press the arrow keys to inspect its files,
  contributors and recent verification time when available.
- **Files** lets you filter by path. Select a file and press **Space** for
  Quick Look. Complete files open directly. For supported text and media
  still downloading, Swell can preview a temporary excerpt from the
  verified beginning. Some formats need the whole file.
- **Files** offers playback for supported media on active transfers. The native
  player requests verified ranges of up to 64 KiB. For partial files, the
  client first fetches the header and tail that macOS uses to identify the
  media. Seeking updates the scheduler's playback window. Missing pieces
  cause buffering. Closing the player clears the temporary priority.
  Codec support depends on macOS.
- Use Command-click or Shift-click for multiple rows. **Actions** and the
  context menu operate on the selected rows. The **Actions** menu keeps
  its selection and submenus while transfer statistics change. Drag in the unfiltered
  **Queue Order** view. **Finish First**, **Normal** and **Background** move
  rows and assign relative bandwidth weights of 12, 4 and 1 while the shared
  rate limit is busy. A move of several torrents is confirmed together.
  Each transfer commits its own folder change independently.
- Use **Tags** in the sidebar to filter the list. Choose **Edit Automatic
  Groups…** to define groups from names, download paths or tracker domains. The selected detail tab follows
  you between rows. Search and filters respect the visible selection.
- The drive button in the status bar reports free space and estimates what
  will be left after the selected files finish, including paused transfers.
  It accounts for space already allocated to those files. If a transfer
  has no file list or selection size yet, the estimate identifies how
  many sizes are missing and shows an upper bound on the free space.

### Check seeding demand

In **Overview → Seeding**, compare demand with the number of upload slots
in use. In this example, Debian is sending **2.0 MiB/s** to two peers,
using **80%** of its **2.5 MiB/s** limit. A third peer is waiting because
both slots are in use.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/seeding-dark.png">
  <img src="docs/screenshots/seeding-light.png" alt="Debian seeding details with two active receivers, one waiting peer, one other complete copy and last-seed protection on.">
</picture>

The contribution estimate uses the last ten seconds of activity. Serving
interested peers earns up to 60 points and sending scarce pieces earns up
to 40 more. Here, serving two of three interested peers earns 40 points.
One of the two received a scarce block, bringing the estimate to **60/100**.

**Today**, **This week** (from Monday) and lifetime uploads are per transfer.
The daily and weekly counters start collecting when you upgrade.

### Activity history

For a longer view, open **View → Activity…** and enable **Record on this
Mac**. Swell samples every ten seconds and keeps up to 24 hours of local
history, capped at 8,640 samples and 262,144 active transfer observations.
Review rates and ratios, discovery by source, transport performance,
hole punches, disk activity, cache use, CPU, memory, reactor latency and
utilization against configured speed limits. Recording is off by default.
You can stop it or clear the saved history from the same window.
**Settings → General → Activity history** controls the same recorder.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/activity-dark.png">
  <img src="docs/screenshots/activity-light.png" alt="Activity showing 15 minutes across all transfers. The latest rates match the status bar at 27.0 MiB/s down and 8.0 MiB/s up.">
</picture>

## Limits, sources and background operation

Set simultaneous downloads in **Settings → Downloads → Download queue**. New libraries
start with four slots. Zero allows all downloads. Existing libraries keep
their saved values, including unlimited queues and the previous 80% setting.
Checking incomplete transfers uses a slot. Seeds and completed selections
can share while other downloads run. Raising a transfer above the slot
cutoff lets an active lower row finish stopping before the new one starts.

**Let stalled downloads yield their slots** is on by default. It takes
effect when the queue has a limit and another download is waiting. After
90 seconds without progress or a ready source, a download can yield its
slot. Repeatedly silent peers get at least three minutes and a chance to
finish requests already in flight. Swell keeps up to two waiting downloads
connected for discovery and rotates them as needed. Sustained evidence of
a useful peer makes a waiting transfer eligible for the next slot.

The speed percentage scales both limits across the whole app. For example,
30 MiB/s at 80% allows 24 MiB/s across all downloads. Peer messages use
part of that allowance, so verified file data can arrive slightly more
slowly. Zero means unlimited in that direction.
Bandwidth schedules use local time. The first matching rule replaces both
global speeds and the percentage preset. Overnight rules continue into the
following day. Equal start and end times cover 24 hours.

**Settings → Bandwidth** and **Transfer → Bandwidth** offer **Unlimited**, **Balanced** (8 MiB/s down,
1 MiB/s up), **Background** (1 MiB/s down, 128 KiB/s up) and a **Custom**
profile. **Use Settings and Schedule** restores your usual limits. You can
also pause or limit transfers for 15 minutes, an hour or until local
midnight. Temporary controls take effect immediately. Use
**Actions → Temporary Controls** for only the selected rows.

Set default goals for new transfers in **Settings → Seeding**. You can
choose a share ratio, active seeding time, a healthy swarm goal and
last-seed protection. Existing transfers keep their saved goals.

Choose **Transfer → Transfer Limits** or right-click one or more torrents
to set upload and download caps in KiB/s, a share ratio or a target number
of active seeding minutes. The panel stays on the original transfers while
you browse the library. **Apply** saves only the fields you edited.
**Cancel** discards your changes. Zero disables a field. Blank fields leave
individual values unchanged in a batch edit.
The first ratio or time goal reached allows automatic pausing, subject to
the copy safeguards below. Resume explicitly to keep sharing.
Changing a goal rearms the stop. With no downloaded bytes, an existing
seed uses the verified payload size as the ratio denominator. A completed
selection uses its selected size. Active minutes exclude pauses and long
sleep gaps.

**Protect the last seed** is on by default. If you have the full torrent,
Swell defers an automatic goal pause until it sees another complete copy.
**Seed until healthy** optionally requires 1–16 other complete copies for
30 seconds. Set it alone or together with the ratio and time goals. Swell
counts distinct connected peer IDs reporting every piece and checks again
before pausing. Reports cannot establish physical independence. Tracker
and DHT estimates never satisfy the goal. You can still pause or remove a
transfer yourself.

In **Settings → Downloads**, turn on **Pause after downloading the selected
files** to stop sharing when the last required piece arrives. The transfer
worker handles this even while the window is busy. It applies to active and
new downloads, including partial selections. A disk check, selecting files
you already have or resuming a complete transfer still allows sharing.
The option is off by default. It does not prevent uploads during a download.

**Add → Create Torrent** hashes a file or folder in the background. Choose
v1 (default), hybrid or v2, the piece size, trackers and private status.
**Review Torrent** opens the saved file in the add sheet. To share the data
you just hashed, choose **Use Source Folder** if the destination is different.
When the location matches, the review shows **Seed from** and **Add Seed**.
The client uses the original file or folder directly, with no second copy.
It opens the originals read-only and verifies every piece before sharing.
Missing or mismatched files stop seeding. Pause before editing the source,
especially on drives where quick edits can share a timestamp. To relink
a source after moving it in Finder, choose **Locate Existing Files…** and
confirm **Use Existing Folder**. The app checks the new source before
saving the location. **Move Data** is unavailable
for originals. Changing the destination in the add sheet restores the regular
download options. Switching to Create and back keeps the reviewed source
read-only. Clearing or replacing the reviewed torrent starts a new draft.
The default download folder stays the same.

**Settings → General → Feeds and Watch Folders** accepts HTTPS feeds and local
folders of `.torrent` files. Configure filters, tags and destination for
each source. Imports default to paused. No source is configured automatically.
The service checks the top level of a watched folder every 15 seconds while
the app is open. It waits for new files to stop changing. A scan can submit
up to eight matches at a time. The engine parses torrent files in the
background before admitting them. Invalid files stay eligible for a retry
while other matches proceed. The app records matches after saving the
library, so a failed save can be retried without adding duplicate rows.
For a checked hybrid torrent, the v1 and v2 hashes refer to the same row.
When one batch contains both the file and a matching magnet, the app
prefers the verified file unless the magnet specifies a file selection.

The original files stay in the watched folder. The app keeps copies of
imported torrent files in `~/Library/Application Support/CpsTorrent/Sources`
for future restarts. On launch it can move unused copies over 30 days old
to the Trash after verifying their contents. It skips this cleanup when
library recovery copies are present.

### Use the menu bar

Turn on **Show Swell in the menu bar** in **Settings → General → Background and notifications**
to keep transfers running when you close the window.
Click the Swell icon to see the last minute of download and upload rates.
These graphs use in-memory samples and work with Activity recording off.
Click a graph to open Activity, or use **Bandwidth** to change profiles,
set a temporary limit or pause all transfers for a while.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/menu-bar-dark.png">
  <img src="docs/screenshots/menu-bar-light.png" width="420" alt="Swell’s wave icon and menu bar panel with live rate charts, bandwidth controls and the first five of eight transfers.">
</picture>

*The example library is downloading at 27.0 MiB/s and uploading at 8.0 MiB/s.
Two more seeds below the visible rows each contribute 1.0 MiB/s. One transfer is paused.*

The busiest downloads and uploads appear first when you open the panel.
Filter by **Downloading**, **Seeding** or **Paused**. Click a transfer to
inspect it in Swell, use its pause or resume button, or right-click for
Finder, magnet links and temporary controls. Use **+** to add a torrent
or magnet link. The **More Actions** menu includes search, settings and quit.

### Notifications and background operation

Preferences in **Settings → General → Background and notifications** take effect immediately.
Notifications are opt-in and require macOS permission. They cover
completion, transfer errors, unavailable drives and low free space.

When downloading, checking or moving files, or serving connected peers,
Swell uses a macOS process activity to keep the network and disk
workers responsive with the window hidden. It releases the activity
when the library goes idle. The Mac and its display can still sleep.

Rate limits and the peer limit apply to running clients. Peer traffic for
magnet previews and DHT index metadata shares the global bandwidth limit
at background priority, even when a preview starts before any transfers.
Tracker traffic, DHT queries and transport headers are outside that budget.
Changing the listening port, uTP setting or session protocol reconnects
active transfers.
Paused transfers stay paused. The app saves the library in
`~/Library/Application Support/CpsTorrent/session.json`. Edits and orderly
shutdowns trigger saves. While transfers run, the app checkpoints changed
counters and progress every 30 seconds. A library with no changes stays
idle. If part of the session cannot be loaded, the app keeps a recovery
copy named `session.json.unreadable-…` before replacing it. A save error stays in the
status bar until saving succeeds.

On Quit, the app hides its windows and stops new work. Transfers finish
pending writes and save verified progress while the client notifies
trackers. The client waits up to 500 ms for each final stopped response,
with requests in parallel. Slow storage can still delay process exit.
Closing the last window while menu bar mode is enabled keeps transfers
running.

Hostnames go through `cps/io/dns`. On macOS, if a direct lookup stalls for
200 ms, the runtime retries through the system DNS service using the same
event loop. The fallback is enabled by `config.nims` for macOS builds.

The app and CLI request a process-local open-file limit of 4,096 when
permitted. They divide available peer slots among running transfers and
reserve room for files, handshakes and session saves. When the slots do
not divide evenly, they keep existing connections and pending dials ahead
of new ones when assigning the remainder. A lower runtime
allowance leaves your saved per-torrent peer limit unchanged. Idle peer slots
rotate when there are more transfers than slots. Disk workers share a cache
for payload files and close scan handles at the end of verification.

## Find torrents and control the library

Open **Search Torrents** with **⇧⌘F**. **DHT Index** searches a catalog
on this Mac. Choose **Start Indexing** to collect public swarm metadata
while the app runs. The client asks DHT nodes for samples of info hashes
and looks up peers that can supply matching torrent metadata. Search
terms stay on this Mac. Contacted nodes and peers can see the client's
address and the hashes it asks about. Indexing starts off and requires
DHT and a direct connection.

Closing Search leaves indexing running. With room to spare, Swell can
request a sample every second, queue 128 hashes and check eight at a
time. It respects each node's refresh interval. Active downloads reduce
the limit to four checks. Bandwidth pressure, a growing queue or a low
peer limit slow collection further. With no spare connection slots,
Swell finishes current work and waits before starting another lookup.
It can resolve v1 torrents and the v1 side of hybrid torrents. Pure v2
torrents are outside this search.
The search window shows the queue and lookup activity. The routing table
keeps a small set of useful contacts per bucket. Its size may stay steady
while the crawler is still talking to new nodes and checking new hashes.

Samples cover only part of the network. A new index can take time to
populate. The client checks the metadata against the requested hash,
skips private torrents and stores up to 50,000 records. A verified hash
identifies the metadata. It says nothing about the publisher or the
contents of the download. Indexing requests no file payload and does
not announce this client as a downloader. Search by name, hash or indexed
file path and browse up to 100 matches per page. Newly verified records
include up to 4 KiB of searchable paths. Choose **Review & Add…** to open
the magnet, inspect files and choose a
destination. **Pause** keeps results searchable. **Clear Index** stops
collection and clears the local catalog without changing the library.

Search can group related results and duplicates. Sort the index by size,
freshness, seed estimate or **Downloadability**, which favors recent
reports with more seeds relative to demand. Estimates older than an hour
drop out of availability ranking. **Check Availability** queries the DHT
for one public result. Index statistics show catalog growth, metadata
success and how often checks return a seed estimate.

In **Settings → Search**, choose whether to index public torrents, include
file names in new DHT searches and group related results. You can also
manage alerts for saved searches there. **Background checks** start off.
With indexing and DHT scrapes enabled,
choose 1, 4 or 12 checks per minute to refresh missing or stale estimates.
Checks pause during downloads and exclude known private torrents. DHT
nodes see your address and the requested hashes. Save up to 24 searches.
Optional notifications watch new local library and index matches. Run
saved provider, feed and folder searches manually.

To measure indexing locally, run
`nim c -r -d:release --threads:on --mm:atomicArc benchmarks/dht_index_throughput.nim`.
The fixture uses six loopback nodes and delayed metadata replies. It
reports verified records, requests, time to first result and shutdown
latency. Real swarms may return duplicate hashes or no reachable peers.

The other sources are Library, Torrent Folder, saved feeds and HTTPS
Provider. A provider can be an RSS, Atom or Torznab endpoint.
For a remote text search, put `{query}` in the URL where the encoded search
term belongs, such as `https://example.org/search?q={query}`. Without that
placeholder the app filters the returned titles locally. Searches run on
submission. Exact names and info hashes rank first in library results.
Selecting a library match opens that transfer. Choose **Review**
on a new result to confirm its files and destination in the Add sheet.
The app ships without a public search provider.

**Settings → General → Remote control** can serve a [local Web UI and API](REMOTE_CONTROL.md).
Enabling it takes effect immediately. The service listens on IPv4 loopback
only, starts off every launch and issues a new key each time it starts.

## Connections and resource use

**Settings → BitTorrent** groups protocol switches by purpose. Peers and
transport covers WebTorrent, PEX, local discovery, magnet peer hints, uTP and hole
punching. The DHT group controls peer discovery, scrapes, data items and
replies to sample requests. Starting the local search index is a separate
choice in Search Torrents. Other groups control tracker requests, web
seeds, sharing modes, request racing and optimistic verification. Save to
apply changes. The client reconnects active transfers when necessary and
leaves paused transfers paused. To clear a torrent's sharing overrides,
use **Peers → Options → Use BitTorrent settings**.

Local discovery uses IPv4 multicast on the system-selected interface.
The Overview shows announcements sent, peers found and any restrictions
or errors. A sent announcement cannot confirm that another machine
received it. A proxy or an explicit network binding disables multicast.
Private torrents and magnets awaiting public metadata stay silent.

Open **Settings → Network → Advanced** and choose **Route**, **Peers**,
**Disk** or **Status**. The editor has its own **Save & Reconnect** button.
Saving validates the profile and local lists before retiring active transfers.
Their queue order and intended running state survive the change. A missing
binding, unreadable blocklist or required proxy password stops the affected
starts. Correct the profile here to resume them.

| Pane | Controls |
| --- | --- |
| **Route** | Bind BitTorrent to a local interface and address or use HTTP CONNECT or SOCKS5. Binding disables local discovery and port mapping. A proxy allows outbound TCP only and disables listeners, uTP, hole punching, UDP trackers, DHT and the persistent peer cache. RSS and HTTPS search use the Mac's system route. |
| **Peers** | Choose the upload policy and automatic or fixed slots per torrent. Optionally use DHT for lookups only, remember useful peers of public torrents and load local IP files. |
| **Disk** | Set the shared read cache (0–512 MiB), pending piece budget (1–1,024 MiB), verification workers (1–8) and write workers (1–4). New libraries use 32 MiB, 64 MiB, two verifiers and two writers. Separate transfers can write concurrently while each transfer keeps its writes in order. |
| **Status** | Refresh the current interfaces, list counts, DHT routing and disk cache activity. |

**Automatic** starts with up to four recipients and adjusts the count as
upload speed, demand and queue pressure change. **Fixed** sets a per-torrent
limit from 1 to 64. Choose 4 for the classic three ranked peers and one
rotating optimistic slot. The upload slot count does not limit how many
peers can send data to you.

The read cache is a shared upper limit. During long sequential uploads it
keeps a smaller set of recent reads. When peers request the same data again,
it protects those ranges from eviction and grows toward the limit. **Status**
shows the adaptive target and protected bytes. A cache hit on the next block
of a prefetched range does not by itself protect the range.

Proxy passwords stay in memory and must be re-entered after a restart.
The username and server are saved. The proxy protocols use an unencrypted
connection to the proxy, so use a trusted connection. DNS for proxy
destinations is delegated to the proxy. The Mac must still reach the proxy
itself. The optional peer cache keeps up to 64 verified contributors per
public torrent for reuse within six hours.

The local blocklist accepts IPv4 and IPv6 addresses, CIDR networks and
inclusive ranges. It filters peer connections. A separate local CSV can
label addresses with country and provider in the inspector. Use
non-overlapping networks. A header is optional. Example contents follow.

```csv
network,country,provider
192.0.2.0/24,Example,Sample network
2001:db8::/32,Example,Sample IPv6 network
```

### Peer and tracker controls

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/peers-dark.png">
  <img src="docs/screenshots/peers-light.png" alt="Ten example peers with their clients, connection sources, protocols, transfer rates and progress.">
</picture>

In this example, six peers send Ubuntu data at a combined **16.5 MiB/s**
and two receive a combined **2.5 MiB/s** from Swell. The sidebar shows the
selected torrent’s download speed. The status bar totals all eight transfers
at **27.0 MiB/s down** and **8.0 MiB/s up**. The peer addresses are examples.

**WebTorrent** is on by default for public v1 and hybrid torrents with
`ws://` or `wss://` trackers. The tracker introduces peers, including
browsers. Metadata and file data travel over a direct WebRTC connection.
Check the **Protocol** column in **Peers** for active WebRTC connections.
The **Client** column identifies the software. A peer running WebTorrent
can also connect by TCP or uTP. The peer inspector shows WebRTC and DTLS.
Double-click a peer and open **Requests** to see both upload and download
queues, plus recently sent and received blocks. While seeding, the peer
can request blocks from you even when your download queue is empty.
**History** includes WebRTC setup, handshake and disconnect events.
The torrent's 64-event history keeps up to six recent WebRTC events
visible when many other peers disconnect.
ICE checks work independently of automatic port mapping. The tracker and
peers can see your public address, as can Google's STUN service. Prefer
`wss://` to authenticate the tracker. Up to eight WebSocket trackers are
active per transfer. Additional entries wait in standby.

Turn WebTorrent off in **Settings → BitTorrent → Peers and transport**.
A proxy, a bound interface, an IP blocklist or Force RC4 also disables it.
With incoming peers disabled, Swell can still initiate outgoing offers.
At least one side must accept offers. When a WebRTC peer leaves, Swell
can send a fresh batch after the tracker's minimum interval, even while
seeding to TCP and uTP peers.
The current implementation uses UDP directly and has no TURN relay fallback.
Web seeds work independently of WebTorrent.

- **Peers → Add Peer** accepts `192.0.2.1:6881` or `[2001:db8::1]:6881`
  for an active public transfer. **History** shows recent introductions,
  disconnects and timeouts for the current run. A closed connection lists
  its source, transport, last operation and the local error when available.
- **DHT nodes** in the status bar counts routing nodes across transfers.
  **Peers → History** shows how many outbound DHT attempts completed a
  BitTorrent handshake for this torrent. Retrying the same endpoint counts
  again. Switching from uTP to TCP within one attempt counts once.
  Recent DHT errors group resets, timeouts and refusals before a connection
  was established. The endpoint count includes each address and port once
  across the latest 64 events. The first lookup requests addresses before
  asking for a swarm estimate on a scheduled refresh.
  The swarm estimate comes from DHT replies and can include peers that
  have since disconnected. A reset during the handshake occurs before
  the client starts exchanging file blocks on that connection.
- **H** means a peer supports hole punching. **Holepunch** marks a direct
  uTP connection matched to a relay introduction on IPv4 or IPv6. Its
  inspector shows the introducer and which end accepted the handshake.
  A late introduction can change **Incoming** to **Holepunch** while the
  connection is open. **Accepted** counts sockets this Mac accepted,
  including introduced peers. A TCP introducer keeps its own source even
  during payload transfers. Double-click it to see successful introductions.
  Auto-NAT controls router mappings. Turning it off leaves the client's
  listeners running and permits direct incoming connections.
  When hole punching is enabled, the client can ask a relay for an
  introduction while dialing a public peer directly. It prefers a peer
  that advertised the target. For DHT contacts, it can also ask another
  connected peer in the same swarm that supports hole punching, even
  with PEX off. This shares the target address and port with that peer.
  The client makes at most one such unadvertised request per torrent
  every five seconds and waits at least 30 seconds before asking that
  relay to try another unadvertised target. A relay decline leaves the
  direct dial running.
- **TEX** indicates advertised tracker exchange support. The **Trackers**
  tab shows each tracker's source, the last exchange, URL counts and
  rejected suggestions with reasons. During negotiation, peers can
  compare fingerprints of their shareable tracker lists. If the lists
  match, **No messages yet** is normal until a new tracker becomes
  available to share. The peer must negotiate the
  extension and send a usable address before a suggestion appears under
  **Peer Exchange**. An accepted tracker is counted as working only
  after a successful response. Suggestions retire after two consecutive
  failures on each applicable swarm. Their history remains available.
  Credentials are omitted from this report. Hover over a tracker row to
  see the address it reported for your connection, if supplied via BEP 24.
  This observation stays in the local inspector and never changes routing.
- Open the information button on a peer for the advertised client, peer ID
  version code, direction, age, encryption, shared extensions, scheduling
  score and byte totals. **Requests** shows active downloads and queued
  uploads. Block response time includes queueing. The socket round trip
  measures the connection to the proxy when one is used. A dash means no
  sample is available. The client only collects these details while open.
- **Disconnect** puts the address on a one-minute cooldown. **Ban IP**
  persists for this torrent. Use **Peers → Options** to unban it or set a
  connection maximum. A blank limit inherits the global setting.
- **Options** also controls initial seeding, share mode and tracker exchange.
  Initial seeding offers pieces with the fewest reported copies first.
  It waits for evidence that individual pieces are spreading
  and can stall with one downloader. Share mode downloads a demanded piece
  at a time to target an upload ratio. It can leave the transfer incomplete.
  Changing these modes reconnects an active transfer.
- **Trackers → Edit Trackers** uses one URL per line and a blank line
  between tiers. **Restore Original** and **Save** release the override.
  A custom list excludes peer suggestions. Exchange is opt-in and requires
  verified public metadata and a connection without a proxy. **Reannounce**
  respects the tracker's minimum interval. Private torrents retain their
  original trackers and do not accept manual peers.

When many transfers start together, Swell leaves room for each swarm’s
first tracker and gives waiting swarms a turn. A slow connection can
yield to an untried tracker and retry later. You may see a tracker wait
briefly while macOS finishes closing sockets. The transfer worker can
keep processing peer traffic and sampling rates during that wait.
**Reannounce** uses the same queue.

## Check incoming connections

Turn off **Settings → NAT → Accept incoming connections** and click
**Save** to close the TCP peer listener on both IPv4 and IPv6. This also
stops automatic TCP forwarding. Established peers and outgoing TCP and
uTP connections keep working. You can turn the listener back on without
restarting transfers.

With uTP enabled, the UDP socket stays open. While incoming connections
are off, an unsolicited uTP request receives no handshake reply. A relay
can still introduce a peer on a public torrent when **Hole punching** is
enabled. The introduction must match the peer address, port and swarm.
Automatic port mapping, if enabled, can still request the IPv4 UDP port.
Swell requests no IPv6 pinholes while incoming connections are off.
The CLI uses the same saved preference when loading a session.

Open **Settings → NAT → Check Router** to check router services.
The check works with automatic mapping disabled and
leaves existing mappings alone. The GUI also requests the router's UPnP
mapping table, even when PCP or NAT-PMP answers first. Each row shows the
external port and its local destination. **This Mac** identifies the local
address, which may include mappings made by other apps.
Swell probes PCP, NAT-PMP and UPnP IGD individually and checks for
IPv6 firewall control.
**Check Router** also reports the client's actual TCP and uTP ports and
address families at the time of the check. These local socket details
remain available on profiles that disable router discovery. The check
does not contact an external service to probe your ports.

Check again to refresh the snapshot. The list stops after 128 entries or
six seconds of table reads. A partial or unavailable list is labeled.
Manual forwarding rules and mappings made through other protocols may
be absent. The command line checks service availability only, without
starting a torrent or loading the library.

```sh
nim c -r examples/gui/torrent/cli_debug.nim --check-router
```

If discovery times out, check Swell's Local Network permission in macOS
and any rules for this build in your network filter. A working command
line check and a failed in-app check can indicate different permissions.
Router discovery uses UDP 5351 for PCP and NAT-PMP, UDP 1900 for UPnP
discovery and the router's advertised HTTP endpoint for UPnP control.
**Check Router** tests access without opening ports. With automatic
mapping enabled, Swell retries failed discovery at increasing intervals
up to five minutes. **Router grants** shows the result for the listeners.

Change **Automatic port mapping** and click **Save** to apply it to the
running listeners. Turning it off stops renewals and asks the router to
remove the mappings granted to this session. **Removing mappings…** stays
visible while the router responds. On a UPnP timeout, the client checks
whether the mapping is gone. It retries once only if the router still lists
the same address, ports, protocol and app description. Check **Router
grants** for a warning if removal remains uncertain. Enabling it again starts
fresh discovery after cleanup finishes. Saving a new listen port or uTP
setting reconnects the active transfers and reopens the listeners.

**Router grants** shows the local and router ports for each transport.
With the updated runtime, a refusal can move one transport from PCP to
NAT-PMP to UPnP IGD while the other keeps its lease. A lost response can
leave a rule on the router. Swell only tries another protocol if it can
rule out a duplicate grant. It can ask a second router for forwarding
when the first router supplies a verifiable upstream route. A shared
carrier address can require help from your provider.

On compatible routers the updated runtime requests temporary IPv6 firewall
pinholes for accepting listeners. IPv6 peers may also connect directly
when the router and Mac firewalls permit it. The absence of an IPv6
control service says nothing about whether the port is open.

**Incoming peers** reports direct public BitTorrent handshakes separately
for IPv4 and IPv6, TCP and uTP. Confirmation lasts ten minutes from the
connection, and resets when its listener or mapping changes. Swell allows
time for a delayed uTP introduction and excludes known hole punches,
WebRTC and local peers. Quiet swarms stay unverified. A missing listener
is unreachable, and a disabled transport is off. No external test service
is used.

Hole punching uses a mutual peer to arrange simultaneous uTP connections.
Turn on **uTP** and **Hole punching** in **Settings → BitTorrent**. Peer
exchange helps the client find relays. Private torrents disable this path.

In **Peers**, double-click a row or click its information button for the
client's name, negotiated features, listen port and introduction history
when available. The app
prefers the name and version the peer supplies in the extension handshake.
If the peer omits it, the app tries to identify the client from its peer ID.

Swell sends its name and app version (for example, `Swell/1.2.5`) in the
extension handshake and as the HTTP and WebSocket tracker User-Agent.
The peer ID keeps the shared `NC` family, the release digits and a random
suffix. Clients that only inspect the ID may show NimCPS or Unknown.

| Label | Meaning |
| --- | --- |
| **H** | The peer advertises hole punching support, or peer exchange reported that capability. |
| **PEX** | The peer supports peer exchange on this connection. |
| **TEX** | The peer advertised tracker exchange. Check **Trackers** for messages, accepted URLs and announce results. |
| **Holepunch** | The peers completed a direct uTP handshake after a relay introduction. An **Incoming** label can change when the relay message arrives late. |

The TCP peer arranges the introduction. The new uTP connection carries
its own data. Only the direct connection counts toward **Holepunch · active**.
**Overview** shows the current count separately from attempts, successes
and the last relay error for this run. A relay that no longer has a link
to a target can report an error even when another route works.
**DHT relays** counts requests for DHT contacts without an advertised PEX
route, declines and verified connections. Hover for the number of matched
CONNECT replies. A relay that does not know the target can decline normally.
**NotConnected** means the relay has no connection to the target. In
**History**, a request says whether the relay advertised the target via
PEX or the client was trying a DHT contact without a hint. The client
waits at least 90 seconds before asking a declining relay for the same
target. A successful introduction followed by a disconnect starts a
30-second wait and preserves any longer refusal. Other relays can still
introduce the peer. These timers are per torrent.

## Debug the torrent runtime without SwiftUI

Run the standalone debug runner without arguments for an offline smoke test
of progress events, peer totals, and shutdown. Use `--offline` to inspect a
local torrent or parse a quoted magnet URI. Both commands skip the GUI
session, networking, and disk logs.

```sh
nim c -r examples/gui/torrent/cli_debug.nim
nim c -r examples/gui/torrent/cli_debug.nim --offline example.torrent
```

A positional file or quoted magnet URI starts a **live transfer** using the
GUI settings. Override the destination with `--dl DIRECTORY` to choose a
different volume for this run. The `--session` option starts unpaused files,
magnets and read-only seeds saved in
`~/Library/Application Support/CpsTorrent/session.json`.
Live magnets reuse verified metadata from the GUI cache when available.
Close the GUI before resuming the same transfers to avoid concurrent writes
to the payload files.

With the matching engine, `--session` honors saved file selections,
per-transfer speed limits and priority weights. Transfers that use DHT
share one service and its `dht.dat` routing table. The runner checks the
identity of each original seed and opens it read-only. Engines without
that capability skip those entries and report failure. Use the GUI for
queue admission, scheduled profiles and ratio or time goals. The debug
runner starts all unpaused entries together.

```sh
nim c -r examples/gui/torrent/cli_debug.nim example.torrent --dl ./downloads
nim c -r examples/gui/torrent/cli_debug.nim --session
```

The runner reads the GUI session without saving changes to it. It respects
automatic pause and exits once all of its transfers have stopped. Live runs log
to stdout and `/tmp/torrent_cli_debug.log`.

The live CLI supports `--bind-interface`, `--bind-address`, `--proxy`,
`--proxy-host`, `--proxy-port`, `--proxy-user`, `--blocklist`, `--locations`,
`--persist-peers`, `--no-persist-peers`, `--dht-read-only`, `--peer-stats`, `--upload-policy`,
`--upload-slots` (0 for automatic or 1–64 for a fixed limit),
`--disk-cache-mib`, `--disk-pending-mib`, `--verify-workers` and `--write-workers`.
To isolate the console log, set `CPS_TORRENT_CLI_LOG` to a path or an empty
value to disable it. Supply a proxy
password via `CPS_TORRENT_PROXY_PASSWORD`. Single-source options include
`--connection-limit`, `--super-seed`, `--share-mode`, `--share-target`, `--ban`,
`--tracker-exchange`, `--tracker` and `--no-trackers`. Use `--help` for values.

Use `--peer-stats` for periodic counts of DHT handshakes and attempts.
The BEP 55 fields show current capable peers, requests queued locally,
matched CONNECT replies, declines, accepted invitations and direct wins.
The `activeInbound` and `activeOutbound` counts use the same confirmed
uTP introductions as the Peers tab and group them by socket direction.
The DHT subset covers requests without a PEX hint and counts completed
introductions separately. A direct win can also have a relay decline.
With an engine that exposes `uploadScheduling()`, the same flag includes
the last upload decision. `sending` counts grants that delivered data,
`pending` counts grants waiting on local work and `idle` counts grants
that were silent for two observations. `waiting` counts interested peers
without a slot. `untried` and `returning` distinguish new interest from
peers with prior demand among those waiting.
`target`, `chokes` and `unchokes` describe the decision that followed.
Check `rateLimited` and `queuePressure` before raising a limit.
The `[PEERS]` report groups the last 64 history events by source, transport,
connection stage and outcome. It omits endpoints and raw errors. Other
debug messages can still identify a torrent or a connection.

## Application structure

```text
examples/gui/torrent/
  app.gui                 UI models, state, actions, reducers
  assets/                 icon master, compiled AppIcon.icns and file and URL handlers
  activity_archive.nim    opt-in local sampling and history retention
  activity_bridge.nim     bounded graph history, tracker and peer diagnostics
  atomic_save.nim         checked temporary writes and atomic replacement
  backup_bridge.nim       library export and staged restore
  bridge.nim              torrent runtime and state synchronization
  cli_debug.nim           UI-free runtime harness
  completion_folders.nim  destinations for incomplete and completed transfers
  connection_bridge.nim   peer commands and connection state for the GUI
  connection_settings.nim binding, proxy and filtering preferences
  connection_worker.nim   network preparation and peer operations
  descriptor_budget.nim   process file limit and peer slots across transfers
  desktop_effects.nim     Finder and clipboard operations
  dht_catalog.nim         bounded SQLite catalog and local search
  dht_exclusions.nim      private swarm exclusions for indexing
  dht_index.nim           DHT sample queue and lookup workers
  dht_resolver.nim        timed public metadata lookups
  download_policy.nim     completion rules shared by the GUI and CLI
  drive_management.nim    ejection, drive identity and library checks
  duplicate_bridge.nim    review and merge an existing transfer
  file_progress.nim       verified bytes per file, including shared pieces
  incoming_peers.nim      shared TCP and uTP routing with a handshake deadline
  index_worker.nim        index lifecycle and search requests
  json_writer.nim         streaming JSON output for the library and session
  library_bridge.nim      batch actions, import receipts and drive changes
  library_undo.nim        apply and reverse edits by transfer identity
  location_bridge.nim     per-transfer stop, relocation, save and resume
  magnet_cache.nim        verified, local info dictionaries for magnets
  peer_diagnostics.nim    peer capabilities and connection history
  piece_map.nim           piece states shared by the GUI bridge and CLI
  piece_strip.nim         compact transfer progress data and verified snapshots
  port_mapping.nim        shared leases, status, router check and cleanup
  preview_bridge.nim      file-list previews and verified media reads
  protocol_settings.nim   protocol preferences and transfer overrides
  queue_bridge.nim        slot assignment, preemption and seed targets
  relocation.nim          checked payload copies and cleanup across volumes
  row_schema.nim          shared wire layout for the Nim and Swift generators
  row_writer.nim          compact full and incremental row encoding
  seed_insights.nim       observed copies, demand and contribution
  source_bridge.nim       background validation of automatic imports
  temporary_profiles.nim  restore pauses and rate limits at their deadlines
  tracker_display.nim     tracker address formatting and redaction
  transfer_lifecycle.nim  queue observations and per-transfer upload history
  tracker_exchange_bridge.nim  tracker exchange diagnostics and sources
  transfer_policy.nim     queue weights, limits, tags and seeding settings
  components/             sidebar, details, files, peers, trackers, settings
  swift/                  native library, charts, playback, creation and background services
```

The bridge derives action IDs from the declaration order in `app.gui`. Library
progress uses byte counters from the client. The bridge samples detailed peer,
file, tracker and piece data for the visible tab on the next progress event.
The Files tab reuses the whole transfer's verified fraction for single files.
For multi-file torrents it counts verified ranges from a compact bitfield
outside the client lock, caching the result until membership changes.
It also records a final file and piece snapshot on pause. The piece view draws
the grid in 16-row sections as they scroll into view.

## Development

See the [verification report](VERIFICATION.md) for the GUI and SSD checks,
public Ubuntu transfer, regression coverage and local benchmark results.

For local development checks, start from a checkout without
sibling CPS projects, follow [Install dependencies](#install-dependencies)
and leave `GUI_CLI` unset. This exercises the revisions in `nimble.lock`.
The Nim command includes the offline CLI tests. [CI](.github/workflows/ci.yml)
restores or builds [static OpenSSL](#build-a-distributable-zip) once and
shares it with the test jobs. The Mac runners try the Homebrew bottle for Nim and
fall back to the standard installer if it differs from the stable channel.
Three groups run the Nim and CLI tests alongside the interface tests and
the app build. Signing the update and publishing it require all five jobs
to pass.

CI caches the installed Nimble packages and registry index by OS,
architecture, tool versions, manifest, lockfile and setup files. Each job
verifies the cached files and regenerates its paths. An incomplete restore
falls back to a clean install. The static OpenSSL cache key includes the
pinned build script, architecture, macOS SDK and Clang version. Each job
checks the library hashes before linking.

Nim generates C sources in a fresh directory at a consistent path.
[ccache](https://ccache.dev/) reuses matching compilations, with a 96 MB
limit per job. Release objects have their own cache, separate from tests
and keyed by the macOS SDK and compiler. Every build links a new bridge,
packages a new app and runs the checks. The app, signing tools and keys
stay out of the caches. A successful master push signs and publishes a new
update. **Run workflow** repeats the checks without publishing.

To repeat one group, use its one-based index and group count, for example
`CPS_TEST_SHARD=2/3 nimble test`. This runs tests 2, 5, 8 and so on. Leave
the selector unset to run the full suite.

```sh
nimble test
```

Tests cover binary request/patch round-trips, malformed-frame rejection, and a
dispatch latency harness. In-memory tests cover shared file boundaries,
priority persistence, magnet resume, removal, command routing, visible tab
updates and recheck status. Loopback and worker tests cover incoming TCP and
uTP, partial handshakes, independent starts and pauses, shutdown during a
blocked read, thread lifetimes, descriptor limits, and router discovery and
mapping with a local gateway fixture.
The `cps-bittorrent` suite covers protocol behavior.

The optional [Lean policy checks](tests/formal/README.md) compare Swell's
transfer decisions with independent expectations. Run `nimble testContracts`
with Python 3 and the specified Lean toolchain installed. The probes use
isolated test data and leave the running app and your library alone.

The matching GUI generator advertises support for append updates in request
flag bit 0 and indexed updates in bit 1. New rows can be appended in a batch.
Progress, metadata, seeding goals and tag edits can refresh individual rows.
First loads, removals, changes affecting queue admission and older generators
use full snapshots.

On macOS, run the Swift harness to exercise the generated Swift
reducers, library controls, drop decoding and Swift-to-Nim dispatch. This uses
a fresh output directory and does not start the app or load your session.
Use a fresh output directory when rebuilding the app after editing custom Swift
sources, since the generator can preserve existing copies.

```sh
tests/gui/run_swift_tests.sh
tests/gui/run_remote_tests.sh --web
scripts/build_macos.sh
tests/gui/check_bundle.sh
tests/gui/run_swift_tests.sh --quit-store "$PWD/out/Swell.app"
```

Run the optional benchmarks separately.

```sh
nim c -d:release benchmarks/shutdown.nim
benchmarks/shutdown 15 silent
nim c -d:release -r benchmarks/library_patch.nim
nim c -d:release -r benchmarks/file_samples.nim
tests/gui/run_swift_tests.sh --benchmark
```

The quit test uses disposable empty and 15-seed libraries. It opens the
limits panel, switches selection, applies a change and quits inside a
main-queue callback. It checks the restored limit and payloads on relaunch.
The shutdown benchmark times
the bridge separately, including a loopback tracker that ignores stopped
announces in `silent` mode.

The native client negotiates compact transfer, file and peer rows with
the bridge. It can replace just the changed rows. Overview also acknowledges
its last chart update so the bridge can send new samples only. On a missed
update, changed selection or expired history, the bridge sends a fresh
snapshot. The CLI and older clients can keep using JSON.

The Nim benchmark compares JSON and compact encoding, including idle ticks
for 500 seeds and cached maps with 250,000 pieces. The Swift benchmark uses
frames written by Nim and times applying full and incremental updates,
including large file lists and a 10,000-transfer library. It also measures
the cost of reordering filtered results when a speed changes. These timings
exclude SwiftUI rendering and disk I/O. Run
`tests/gui/run_swift_tests.sh --render` to measure native sidebar layout
separately.

For an optional live scheduler check, run the following from the app root.
The test creates three private loopback transfers in a temporary home and
checks weighted download and upload shares under a shared 2 MiB/s cap. It
needs the matching engine and does not open the normal GUI session.

```sh
nim c -d:release examples/gui/torrent/cli_debug.nim
python3 tests/gui/loopback_priorities.py --cli examples/gui/torrent/cli_debug
```

To test the packaged bridge, run
`bash tests/gui/run_swift_tests.sh --download-store "$PWD/out/Swell.app"`.
This drives the generated Swift store through 15 private transfers and
switches between Peers and Pieces while data arrives. It measures verified
download shares for 18 seconds after warmup under a shared 24 MiB/s limit
and checks each reported piece on disk. The timings cover action dispatch
and exclude rendering. Allow about 2 GiB of temporary space. The fixture
uses a disposable home and binds to loopback.

To test automatic queueing, build Swell with the locked dependencies
and run `bash tests/gui/run_swift_tests.sh --queue-store "$PWD/out/Swell.app"`.
This test runs the real 90-second stall timer with four download slots,
five private downloads and one read-only seed on loopback. It checks that
the replacement makes progress, a new peer wakes the original download,
and the fifth row restarts after the first finishes. It verifies both the
downloaded file and the read-only original and checks the saved queue.

To check the rate chart under load, run the `--download-store` command with
`CPS_TEST_DELAY_DISPLAY=1` before it. This pauses the test window’s
main thread for 6.5 seconds, then checks that the chart kept the transfer
readings and reported the display delay. The running app is unaffected.

For a live timing check, launch the app with `CPS_TORRENT_TIMING=1`.
For 15 minutes, the app prints a **Sampling** summary to standard output
about every 10 seconds. It covers every running transfer, including
unselected rows. The summaries contain counts and timings only.

- `within50Ms` and `within100Ms` count intervals within 50 or 100 ms of
  one second. Divide by `intervals` for the fraction that met each target.
  `interim` counts row updates between scheduled chart readings.
- `maxIntervalMs` is the longest time between real readings for one
  transfer. For that interval, `longestLatenessMs` measures how late
  the engine sampled, `longestPreparationMs` measures time from capture
  to the UI queue and `longestDeliveryMs` measures time in that queue.
- `gaps` counts intervals over 2.5 seconds. `stale` counts active rows
  without a recent sample. A delayed display can catch up from queued
  readings. If the engine missed a reading, the graph leaves the gap.

For a single fast source, the transport check downloads a private test
file from libtorrent over TCP and again over uTP. Each run checks the
transport shown in Peers, times the connection through verified completion
in the Swift store and compares the saved file byte for byte. Set
`PYTHON` to an interpreter with libtorrent 2.x bindings. By default
each file is 128 MiB and the download limit is 24 MiB/s. Use the same
file size and limit when comparing two builds. The results include GUI
polling time and the local filesystem cache.

```sh
bash tests/gui/run_swift_tests.sh --transport-store "$PWD/out/Swell.app" --repeat 3
bash tests/gui/run_swift_tests.sh --transport-store "$PWD/out/Swell.app" --uncapped --size-mib 256 --repeat 3
```

The optional hole punching fixture needs the Python libtorrent 2.x bindings.
It uses a disposable home directory and loopback only. These cases exercise
both arrival orders on IPv6. Omit `--ipv6` for IPv4.

```sh
python3 tests/gui/loopback_holepunch.py --cli examples/gui/torrent/cli_debug --ipv6 --introduce-first
python3 tests/gui/loopback_holepunch.py --cli examples/gui/torrent/cli_debug --ipv6 --sustained --connect-delay 23 --withdraw
```

To check the Peers tab against a built macOS bridge, run
`bash tests/gui/run_swift_tests.sh --peer-store "$PWD/out/Swell.app"`.
Set `PYTHON` to the interpreter with libtorrent installed. The generated
Swift store runs without opening a window. The fixture checks that a late
IPv4 introduction updates the same row, an early IPv6 introduction is
identified, and the TCP introducer's label follows actual payload activity.
Append `--withdraw` to send a BEP 10 withdrawal immediately after each
valid introduction. The negotiated introduction must still count once.
Append `--no-incoming` to test switching off the TCP listener with the
relay still connected. The fixture checks that the port can be rebound,
only an introduced uTP peer gets through, and the saved preference persists.
The CLI equivalent starts with the listener off. Build the fixture CLI
with `-d:torrentHolepunchFixture` to allow a loopback-only magnet peer.

For the discovery and tracker exchange UI fixtures, see the setup notes
in [loopback_dht_index.py](tests/gui/loopback_dht_index.py) and
[loopback_tex.py](tests/gui/loopback_tex.py). Both use a separate QA
session with port mapping disabled.

## License

MIT

