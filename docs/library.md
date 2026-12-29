# Library and storage

[Swell](../README.md) · [User guide](README.md)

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

### Keyboard shortcuts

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
  <source media="(prefers-color-scheme: dark)" srcset="screenshots/commands-dark.png">
  <img src="screenshots/commands-light.png" alt="The command palette over the library, with Add Torrent selected and shortcuts to search, Activity and the transfer tabs.">
</picture>

## Save a smart collection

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
  <source media="(prefers-color-scheme: dark)" srcset="screenshots/collection-dark.png">
  <img src="screenshots/collection-light.png" alt="The Seeds to keep smart collection matches three transfers by seeding status, upload activity, available copies and folder.">
</picture>

## Finder and Shortcuts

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

## Download folders and external drives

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
  <source media="(prefers-color-scheme: dark)" srcset="screenshots/drives-dark.png">
  <img src="screenshots/drives-light.png" alt="Download Drives showing Media SSD, estimated free space after downloads, safe ejection and library integrity checks.">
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

## Back up or restore the library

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

## Change download folders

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

## Create a torrent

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

## Feeds and watch folders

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
