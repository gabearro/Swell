# Swell user guide

Press **⌘K** in Swell to find a transfer, setting, or command. For help
offline, choose **Help → Swell Help**.

| Topic | Common tasks |
| --- | --- |
| Getting started | [Install](#install-the-mac-app) · [Update](#keeping-swell-up-to-date) · [Upgrade from CpsTorrent](#upgrading-from-cpstorrent) · [Add a torrent](#first-transfer) |
| Using Swell | [Keyboard shortcuts](library.md#keyboard-shortcuts) · [Menu bar](#use-the-menu-bar) · [Smart collections](library.md#save-a-smart-collection) · [Default settings](#default-settings) |
| Files and drives | [Move a download](library.md#change-download-folders) · [Check a drive](library.md#prepare-a-drive-or-check-the-library) · [Back up your library](library.md#back-up-or-restore-the-library) |
| Transfers | [Select files and stream media](transfers.md#file-selection-and-streaming) · [Read the piece map](transfers.md#read-the-piece-map) · [Check seeding demand](transfers.md#check-seeding-demand) |
| Scheduling | [Manage the queue](transfers.md#download-queue) · [Set speed limits](transfers.md#bandwidth-limits-and-schedules) · [Set seeding goals](transfers.md#seeding-goals) |
| Discovery | [Search for torrents](networking.md#search-for-torrents) · [Import from feeds and folders](library.md#feeds-and-watch-folders) · [Create a torrent](library.md#create-a-torrent) |
| Connections | [Peers and trackers](networking.md#peer-and-tracker-controls) · [Incoming connections](networking.md#check-incoming-connections) · [Web UI and API](../REMOTE_CONTROL.md) |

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

If your copy lacks the update command, install the latest release manually
once. Local development builds show **View GitHub Releases…** and leave
your locally built app in place.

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
the folder controls in **Overview**. See [Change download folders](library.md#change-download-folders)
for moving data and locating an existing copy.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="screenshots/add-dark.png">
  <img src="screenshots/add-light.png" alt="Review Torrent showing a DHT estimate of 832 peers and all 11 Sintel files selected for download to Media SSD.">
</picture>

Swell can [check the swarm](transfers.md#swarm-estimates-and-magnet-links)
and fetch a magnet’s file list before you add it. These checks can share
the torrent hash and your IP address with trackers and peers. You can add
the transfer while Swell waits for replies.

If you add a single torrent that already exists, choose **Show Existing**
or **Resume**. Once Swell verifies the metadata, you can also choose
**Use Existing Files…**. For a public torrent, review any new tracker
hosts before merging them. Announcing shares your IP address and the
torrent's info hash with those hosts. Private torrents keep their trackers.

## Default settings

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

## Use the menu bar

Turn on **Show Swell in the menu bar** in **Settings → General → Background and notifications**
to keep transfers running when you close the window.
Click the Swell icon to see the last minute of download and upload rates.
These graphs use in-memory samples and work with Activity recording off.
Click a graph to open Activity, or use **Bandwidth** to change profiles,
set a temporary limit or pause all transfers for a while.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="screenshots/menu-bar-dark.png">
  <img src="screenshots/menu-bar-light.png" width="420" alt="Swell’s wave icon and menu bar panel with live rate charts, bandwidth controls and the first five of eight transfers.">
</picture>

*The example library is downloading at 27.0 MiB/s and uploading at 8.0 MiB/s.
Two more seeds below the visible rows each contribute 1.0 MiB/s. One transfer is paused.*

The busiest downloads and uploads appear first when you open the panel.
Filter by **Downloading**, **Seeding** or **Paused**. Click a transfer to
inspect it in Swell, use its pause or resume button, or right-click for
Finder, magnet links and temporary controls. Use **+** to add a torrent
or magnet link. The **More Actions** menu includes search, settings and quit.

## Notifications and background operation

Preferences in **Settings → General → Background and notifications** take effect immediately.
Notifications are opt-in and require macOS permission. They cover
completion, transfer errors, unavailable drives and low free space.

When downloading, checking or moving files, or serving connected peers,
Swell uses a macOS process activity to keep the network and disk
workers responsive with the window hidden. It releases the activity
when the library goes idle. The Mac and its display can still sleep.

## Saving and quitting

The app saves the library in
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

[Back to Swell](../README.md) · [Build from source](development.md)
