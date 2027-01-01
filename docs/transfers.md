# Downloads and seeding

[Swell](../README.md) · [User guide](README.md)

## Open a transfer

While **Opening torrent** appears, the app is reading local information.
Two sources can open concurrently. You can pause a pending start or
remove it before the read finishes. With **Pause All**, each entry switches
to Paused as soon as its own connections close.

In **Add Torrent**, select a `.torrent` file or paste a magnet link to
review the file list and estimated space needs. Swell checks its cache
and automatically requests missing magnet metadata. You can stop or retry
that lookup, or add the magnet immediately and choose files later.
**Start paused** saves your choices without starting a payload download.

### Swarm estimates and magnet links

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

## File selection and streaming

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
in order. Both priorities survive a restart. During playback a seek moves
the deadline window to the requested position. Ending the preview restores
the saved priorities.

**Files** lets you filter by path. Select a file and press **Space** for
Quick Look. Complete files open directly. For supported text and media
still downloading, Swell can preview a temporary excerpt from the
verified beginning. Some formats need the whole file.

### Video player

Choose **Play** or **Stream** in **Files**. By default Swell opens video
in the app macOS associates with that file type. To always use the built-in
player, choose **Settings → Library → Playback → Video player → Swell**.
Audio previews and Quick Look are independent of this preference.

A finished video normally opens directly from disk. For a video still
downloading, Swell buffers the header and, for indexed movies, the end of
the file. It serves verified ranges to the chosen app over a temporary
connection on this Mac. Keep the stream window open while watching. Close
it to stop serving the video and restore the saved download priorities.

If the app cannot open the stream or only probes it, Swell tries its
built-in player. Choose **Play in Swell** to switch manually. Some players
accept a stream but cannot decode its picture or seek within it.

You can also play a completed file while the transfer is paused. Swell
rechecks the whole file before handing it to another app. The built-in
player checks pieces as it reads them. Neither check resumes the transfer
or contacts peers. Keep the original torrent or cached metadata and the
download drive available. Resume the transfer first if the file is incomplete.

Codec support depends on your Mac. For some HEVC MP4 files, Swell can
adapt the video format tag for QuickTime or the built-in player without
changing the saved file. QuickTime uses a local stream in this case,
even for a finished video.
If macOS cannot decode the video, try opening the finished file in another
player.

## Progress and verification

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

A paused piece map shows the last verified state. After a clean stop,
Swell can use a one-time checkpoint in `Resume` to skip unchanged files on
drives with reliable file IDs and timestamps. Missing, changed or uncertain
files get checked again. During a disk check the ring shows the proportion
examined. Pausing mid-check keeps the previous verified snapshot.

On **exFAT**, an edit can leave a file’s size and timestamp unchanged.
Swell verifies every byte before seeding, including when you reopen the app
or resume a paused torrent. It reads ahead and checks neighboring pieces
in parallel when workers are available. Large libraries can still take time.
Open **Overview → Transfer diagnostics** to see how many pieces were reused
and why a scan was needed.

On external drives that report no sparse file support, new files grow as
pieces arrive. A piece near the end can still allocate most of the file.
On case-insensitive volumes the client checks for conflicting file and folder
names, including Unicode variants, before it opens the payload. If a file
being written is replaced in Finder, the transfer stops. Choose **Recheck**
to verify the files before continuing.

### Optimistic verification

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

A single source cannot provide agreement. Small pieces, limited peer
queues and files being streamed can also leave the amber count at zero.
Diagnostics show the sampling rate, extra requests and duplicate bytes.
The scheduler spends at most one sample request per 32 ordinary requests
and backs off when few samples help. It checks whether the extra replies
can arrive before completion. A group can start while requests are still
queued, then useful replies earn the next group.

## Read the piece map

In **Pieces**, choose **State** for your progress, **Requests** for
outstanding blocks, or **Availability** to see how many connected peers
report a copy of each piece.
Gray means no peer reports a copy, including when you have the piece
yourself. The strongest blue marks the rarest available pieces. Lighter
contrast marks more common pieces. If every available piece has the same
count, they share one shade. Hover over a tile for the exact count.
The scale changes with the swarm. Normal downloads favor partial work and
rare pieces, so a group of scarce pieces can fill in together.
Auto zoom enlarges small grids. Use **Next active**, jump to a one-based
piece number or select a tile and press the arrow keys to inspect its files,
contributors and recent verification time when available.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="screenshots/pieces-dark.png">
  <img src="screenshots/pieces-light.png" alt="The Pieces tab showing 1,860 of 2,920 pieces verified, with active requests marked by dots in the grid.">
</picture>

Switching rows in **Pieces** keeps the zoom and display mode. For most
running transfers, the grid opens with the last exact sample while the
client refreshes block requests and availability. On the first visit,
Swell preserves the grid while it prepares the availability colors and
combines incoming updates so the first frame can finish. Very large maps
load on demand. For transfers with more than 128 files, the inspector fetches the
file layout when you inspect a piece. You can jump to a piece before its
file names arrive.

## Inspect and organize transfers

**Overview** graphs transfer rates, verification, disk reads and writes,
active requests, peers and write pressure. Open diagnostics for the current
reason a transfer is waiting, recent checks, tracker changes, port mapping
and hole punching. With four or more active transfers, Swell groups routine
background updates around the selected transfer’s readings. Pause, completion
and other state changes still update immediately.

The chart keeps up to 120 readings in memory. A late
redraw preserves the readings collected in between. More than 2.5 seconds
between samples leaves a gap. Choose **Sampling** in the event list to
check for late network timers, missing samples or delayed updates.
When Swell can identify a useful next step, the diagnosis offers an
action such as changing the queue priority or checking the destination.

Expand [**Seeding**](#check-seeding-demand) in **Overview** to see who is
receiving data, who is waiting and what may be limiting uploads.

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

## Download queue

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

## Bandwidth limits and schedules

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

Rate limits and the peer limit apply to running clients. Peer traffic for
magnet previews and DHT index metadata shares the global bandwidth limit
at background priority, even when a preview starts before any transfers.
Tracker traffic, DHT queries and transport headers are outside that budget.

## Seeding goals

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

### Check seeding demand

In **Overview → Seeding**, compare demand with the number of upload slots
in use. In this example, Debian is sending **2.0 MiB/s** to two peers,
using **80%** of its **2.5 MiB/s** limit. A third peer is waiting because
both slots are in use.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="screenshots/seeding-dark.png">
  <img src="screenshots/seeding-light.png" alt="Debian seeding details with two active receivers, one waiting peer, one other complete copy and last-seed protection on.">
</picture>

The contribution estimate uses the last ten seconds of activity. Serving
interested peers earns up to 60 points and sending scarce pieces earns up
to 40 more. Here, serving two of three interested peers earns 40 points.
One of the two received a scarce block, bringing the estimate to **60/100**.

**Today**, **This week** (from Monday) and lifetime uploads are per transfer.
The daily and weekly counters start collecting when you upgrade.

## Activity history

For a longer view, open **View → Activity…** and enable **Record on this
Mac**. Swell samples every ten seconds and keeps up to 24 hours of local
history, capped at 8,640 samples and 262,144 active transfer observations.
Review rates and ratios, discovery by source, transport performance,
hole punches, disk activity, cache use, CPU, memory, reactor latency and
utilization against configured speed limits. Recording is off by default.
You can stop it or clear the saved history from the same window.
**Settings → General → Activity history** controls the same recorder.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="screenshots/activity-dark.png">
  <img src="screenshots/activity-light.png" alt="Activity showing 15 minutes across all transfers. The latest rates match the status bar at 27.0 MiB/s down and 8.0 MiB/s up.">
</picture>
