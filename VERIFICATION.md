# Swell verification

Swell was previously called CpsTorrent. Historical results retain the
bundle name used in each test. Current builds produce `out/Swell.app`.

## December 26, 2026 — TCP teardown and transfer timers

An 18-minute profile of build 11 on macOS 27.3.1 found nine periods when
the reactor accumulated no measurable CPU time for at least 300 ms. The
longest lasted 958 ms. Eight periods had stack samples. In all eight, at
least two samples showed the worker in `closeCarrier → tcpStreamClose →
close`. The profile does not identify why the kernel delayed the close.

The [engine benchmark](https://github.com/gabearro/cps-bittorrent/blob/604b301a359d489ee0de04844101a576979fe2c8/benchmarks/tcp_close.nim)
runs 22 progress timers on one worker. It fills a loopback socket and
forces a one-second linger just before the second reading. The blocking
socket configuration is specific to the benchmark.

| Optimized build | Longest interval on plain TCP | With a prefix and MSE | Within 50 ms of target |
| --- | ---: | ---: | ---: |
| Ordinary stream close | 1,972 ms | 1,968 ms | 0 of 44 |
| Peer close using the blocking pool | 1,002 ms | 1,002 ms | 88 of 88 |

The ordinary close delayed the second reading, so the fixed-duration test
recorded fewer intervals. Swell still closes the stream, wakes pending
readers and unregisters the original handle on the reactor. The blocking
pool releases the last descriptor and joins before library unload. If all
eight slots are in use or duplication fails, the peer closes inline.

## December 26, 2026 — Finder and Dock icon

The original Swell preview passed the image size checks, but macOS 27
drew the wave on a second silver tile at some sizes. The
[bundle test](tests/gui/check_bundle.sh) now checks the placement of
the graphite tile in the ICNS file and inspects the image returned by
`NSWorkspace` for the packaged app. On macOS 27.3.1 the corrected icon
showed one tile at 16, 18, 24, 32, 36, 48, 64, 128, 256, 512, 1024 and
2048 pixels. The source PNG stayed unchanged.

## December 26, 2026 — Updates, peer rates and piece selection

The current Peers table keeps an introducer's original source throughout
downloads and uploads. Only the introduced uTP connection can become
**Holepunch**. Earlier tests below describe the source labels of older builds.

The [update controls test](tests/gui/run_swell_update_tests.sh) runs Sparkle
inside a disposable macOS app with a separate bundle ID and preferences.
The [signing test](tests/gui/run_swell_feed_tests.sh) signs a copy of the
app with a temporary key. It checks the feed, build number, hardware,
target OS and archive, then rejects changed metadata and an altered ZIP
of the same size. Neither test needs the release key.

A separate loopback test used Sparkle 2.11.1 with two ad hoc signed builds
of a disposable app. Build 1 downloaded build 2 and scheduled installation
on quit. After normal termination, the new bundle passed code signature
verification and opened as build 2. Separate tests with an edited feed,
altered ZIP, wrong bundle ID and unchanged version all left build 1 intact.

For the [transport test](tests/gui/loopback_transport_store.swift), the
same transfer remained selected in Peers while a libtorrent 2.0.15 seed
served 96 MiB over TCP and again over uTP. Before the sidebar and peer rows
shared a rate sample, 8 of 9 TCP readings and 12 of 13 uTP readings differed
by more than 1 B/s. The largest difference was 0.66 MiB/s. With the new
bridge, all 9 TCP and 10 uTP readings matched. Both files passed a byte
comparison. Four [relay tests](tests/gui/loopback_peer_store.swift) also
checked that the table and sidebar agreed during nonzero uploads, including
IPv4 and IPv6 with TCP listening disabled.

An [engine replay](https://github.com/gabearro/cps-bittorrent/blob/85566dcf630335498c7c2bb172b483f9432d0d94/benchmarks/piece_distribution.nim)
exercised 640 refills on 18,741 pieces of 256 KiB. With uniform availability
and a peer suggesting consecutive low indices, the old picker selected all
640 pieces in the first tenth. The updated picker selected 103 there in one
run and used all ten regions. Exact counts vary with randomized ties. When
only the last 30% had a single copy, the updated picker chose all 640 from
that region, even with repeated suggestions for more common pieces.
The [heatmap tests](tests/gui/test_torrent_activity.swift) cover missing
copies, ties, different swarm sizes and exact counts above 62.

## December 26, 2026 — One-second chart sampling

A peer change used to restart the one-second progress timer. If the
change came halfway between readings, the chart discarded that early
update and waited another second. Work queued on the transfer worker
could stretch the interval further.

The [engine](https://github.com/gabearro/cps-bittorrent/blob/4a29a16e15341cae25ff49b1c97cc803a4bf5e9a/src/cps/bittorrent/client.nim)
now captures rate counters when a monotonic timer fires. Row updates
between heartbeats leave the deadline alone. The bridge keeps the real
capture times, even when the window is too busy to display them at once.

In a 90-second comparison on the same busy Mac, each process ran 18
in-memory transfers on one worker. Six uploaded simulated data, six
changed peer counts and six stayed idle. The measurements cover the
engine, event consumer and chart filter, with no external network I/O.

| Build | Chart intervals | Median | 95th percentile | Longest | Within 50 ms of 1 s |
| --- | ---: | ---: | ---: | ---: | ---: |
| CpsTorrent at `c2ebc56` | 1,419 | 1,006 ms | 1,512 ms | 1,559 ms | 76.2% |
| Swell development build | 1,602 | 1,000 ms | 1,005 ms | 1,049 ms | 100% |

The [engine benchmark](https://github.com/gabearro/cps-bittorrent#progress-under-load)
exercises the timer independently. Its `phase` case deliberately blocks
the only worker for 882 ms. In a separate end-to-end simulation of that
case, the longest plotted interval fell from 2.37 to 1.37 seconds.
A worker that cannot run still misses deadlines. The chart never inserts
points for those misses.

The [delayed display test](tests/gui/loopback_download_store.swift) also
ran against a portable Swell development build. The 15 private loopback
transfers sustained 24.00 MiB/s under a shared 24 MiB/s cap. The selected
transfer retained seven readings while the window was blocked for 6.5
seconds. The timing report covered 165 intervals across the library.
The longest was 1,002 ms.

## December 26, 2026 — Background transfers and rate history

The chart can lose readings in two different places. When the main thread
falls behind, the bridge used to discard earlier readings from the same
poll. When the transfer worker itself falls behind, there are no readings
to display. The chart now retains the original timestamps in the first
case and leaves a gap in the second. **Sampling** events distinguish
network timer delays, missing samples, update preparation and display lag.

The [download fixture](tests/gui/loopback_download_store.swift) can block
the main thread of a disposable Swift store for 6.5 seconds while 15
private loopback transfers continue under a shared 24 MiB/s limit.

```sh
CPS_TEST_DELAY_DISPLAY=1 bash tests/gui/run_swift_tests.sh --download-store "$PWD/out/Swell.app"
```

| Apple silicon, macOS 27.3.1 | Longest chart interval | Download rate |
| --- | ---: | ---: |
| Previous release bridge, comparison run | 7.00 s | 23.975 MiB/s |
| Updated release bridge | 1.00 s | 23.978 MiB/s |

Both rates are effectively at the cap. The updated store retained seven
readings during the pause and reported a 6.1-second wait for display. A
second run kept six readings with a longest interval of 1.23 seconds.
The comparison used a separate probe to read the old chart format. An
earlier run with that bridge also reproduced the gap and exceeded the
fixture’s six-second request backlog limit on one transfer.

Separately, a live trace caught the reactor ready to run with almost no
CPU time for 5.7 seconds while macOS reported App Nap. A hidden AppKit
probe using the app’s transfer activity changed scheduling priority from
4 to 20. The system log showed socket and timer throttling end, then
return when the activity ended. This check covers App Nap on one Mac.
System sleep, sustained contention or a slow device can still delay work.

## December 24, 2026 — Clean builds and CI

The app and engine now pin their dependencies by Git revision. A fresh
Nimble home reproduced the failures with the older tagged sources. The
app's completion-folder code needed `sequtils` even with the older API.
The older runtime also failed to compile the engine's asynchronous code.
The [build instructions](docs/development.md#install-dependencies) describe how to
select the tested revisions without local sibling checkouts.

The [GUI job](https://github.com/gabearro/cps-native-gui/actions/runs/51607778405)
ran 18 generator suites under each of three memory managers and one
Swift lifecycle suite. The expanded tests caught a generated SwiftUI
`ProgressView` receiving a binding instead of a numeric value. The
regression test compiles the generated Swift.

For the [engine](https://github.com/gabearro/cps-bittorrent/commit/8ad4c3698006381f0ee19178bd1cdd789f2a31ac),
all 97 offline suites passed locally under ARC, ORC and AtomicARC. All
27 worker-pool suites passed. Diagnostic tools and public swarm downloads
remain opt-in. The paced upload test had waited on a channel the writer
could drain into a private queue before the test inspected it. It now
checks the reserved blocks and the choke decision. The worker-pool
transfer suite passed 12 consecutive runs on emulated x86-64 Linux and
10 on Apple silicon with the original timeout.

An additional loopback run passed 12 libtorrent 2.1.3.0 checks, including
late CONNECT messages, relay disconnects and simultaneous connections.
The HTTPS fixture exercised tracker announce and scrape, redirected web
seeds and hostname checks through HTTP CONNECT and SOCKS5.

A clean app build used only the locked dependencies. All 23 Nim suites,
the CLI checks, 48 Swift checks and five remote-control and WebKit checks
passed. The CLI verified 3,994,086 bytes across 44 files and a boundary
fragment. An independent Python peer also supplied a verified tracker.
The [CI workflow](.github/workflows/ci.yml) builds and checks the signed
bundle and exercises Quit with disposable libraries. In six local runs
the window hid in 12.8–23.8 ms and the process exited in 27.1–176.2 ms.
Both the empty library and the 15-seed library reopened successfully.
These times describe the local fixtures with responsive storage.

The locked bridge verified 128 MiB apiece over TCP and uTP and sustained
23.98 MiB/s under a 24 MiB/s cap across 15 private transfers. With TCP
listening off, introduced uTP transfers still worked over IPv4 and IPv6.
The Peers view showed the TCP introducer as Relayed only during payload
exchange. In the delayed introduction test the existing IPv4 row changed
from Incoming to Holepunch after the CONNECT message arrived.

## December 24, 2026 — Quitting and menu behavior

### Quit and resume

An empty library could hang when Quit was called inside a main-queue block.
AppKit entered its termination loop, while the callback needed to leave it
was waiting for that same queue. The worker now starts its join directly
on a background queue. Completion and the reply run in a mode serviced
by [AppKit during deferred termination](https://developer.apple.com/documentation/appkit/nsapplication/terminatereply/terminatelater).
The app hides its windows at the start of Quit. The menu bar preference
still determines what happens when the user closes the last window.

The bridge stops producers, cancels new starts and saves pending edits.
Each transfer can publish its final verified counts as its own writes
finish. Tracker cleanup and saving the resume state overlap. A final
stopped announce gets 500 ms for a reply on Quit, with time already spent
stopping deducted. A normal pause and a completion announcement retain
their own grace periods. The bridge only unloads after a confirmed join.
The three-second join budget cannot bound an operating system write that
is itself blocked on a drive.

| 15 private transfers, median time from bridge dispatch to join | Earlier | Updated |
|---|---:|---:|
| Downloading | 14.0 ms | 5.1 ms |
| Seeding | 14.6 ms | 5.4 ms |
| Responsive tracker | 13.9 ms | 4.8 ms |
| Tracker ignores stopped requests | 1,461 ms | 510 ms |
| Quit 100 ms into a pending pause | 1,352 ms | 406 ms |

These are six alternating local runs per build and scenario. The updated
bridge finished first in all 30 pairs. The benchmark checks unique stopped
requests, verified progress and durable pauses. A separate diagnostic copy
with a 350 ms storage delay and one silent tracker went from 1,816 ms to
503 ms. There is no artificial delay in the client.

An isolated AppKit harness exercised the generated delegate, a hidden
library window and the packaged release bridge. Across 32 launches with
15 private seeds, the median time from Quit to hidden windows was 12.7 ms.
Median process exit was 32 ms, with a maximum of 44 ms. Ten empty-library
launches also completed. These samples exclude public trackers, router
cleanup and external storage. In an earlier staging run the parent process
observed one exit after 12.25 seconds, even though AppKit had already
announced termination after 22 ms. The delay did not recur under sampling.
Its cause remains unknown.

The permanent [quit and reopen test](tests/gui/loopback_quit.py) checks
that changing selection while Transfer Limits is open, applying and
immediately quitting saves the edit to the intended torrent. It verifies
the library identities, restored limits and every payload hash. Separate
bridge tests cover a stalled source, pending pause and removal, a zero
timeout followed by a successful join, and no restart from late polls.

### Menu and panel audit

The sidebar Sort By menu could retain an old selection because SwiftUI
read mutable controls inside closures without new values at the menu
boundary. Its inputs now include the active choice, reverse order and
row density. Before the fix six of eight reopen checks showed a stale state.
All eight passed in each appearance on the updated build. The macOS menu
bar held Queue Priority, Tags, Sort By and Layout open through 12 updates
each and published the latest selection after tracking ended.

The right-click Transfer Limits command could set an editor flag without
presenting anything. After fixing presentation, a native sheet animation
accounted for about 300 ms of closing time. The editor now uses a small
[utility panel](https://developer.apple.com/design/human-interface-guidelines/panels).
One panel stays attached to the original set of torrent IDs. Cancel
discards the draft. Apply closes the window before dispatch and sends
only changed fields. A busy or removed target blocks the batch.

| Time to dismiss with 150 sample rows | Earlier sheet | Updated panel |
|---|---:|---:|
| Cancel | 311 ms | 4.9 ms |
| Apply | 314 ms | 4.1 ms |

These are diagnostic medians of eight clicks per button with live row
updates and no network bridge. The earlier run included profiling.
Separate release checks exercised 108 mouse actions and 36 keyboard actions
with the real bridge. All closed and applied or discarded the right
values. Invalid input expanded the panel to fit the explanation.

| App-owned controls | What was checked |
|---|---|
| App, File, Help and the menu bar item | Settings, Add, Search, Help, Show, pause and resume, last-window preference and Quit. Actions that require a library respect focus and existing presentations. |
| View, sidebar and transfer table | The active tab, sidebar visibility, layout, all 13 sort keys, Reverse Order, Compact Rows, all 11 statuses, groups, tags, clearing filters and selecting visible rows. |
| Transfer, Actions and torrent shortcut menus | Pause, resume, retry, all-transfer actions, queue priority, limits, tags and group rules, reveal, magnet copy, recheck, move, locate and removal. Mixed states use native marks. Pending commands and a separate removal target prevent repeated or redirected operations. |
| Files and playback | All five priorities, mixed selections, filtered rows, read-only seeds, download-only and playback actions, seek ranges and cancellation. |
| Peers and Trackers | Sorting, capabilities, upload and download rates, address copy, inspection, history, disconnect and ban, editing, tiers, peer-suggested trackers and forced announcements. |
| Pieces and Activity | Map layers, zoom, jumps and hit testing, chart windows, metrics and event filters. |
| Add, Review, Create, Search and Sources | File and folder selection, priority choices, torrent formats and sizes, queued opens, DHT retry and clearing, search results, watch folders and feed capacity. |
| Settings | Six panes and their shortcuts, draft preservation, all 20 protocol controls, network and proxy options, mapping state, upload slots, disk workers, bandwidth presets and schedules. |

The audit combined source tracing, Swift and Nim assertions, native
menu actions, simulated services and sample windows. It did not issue
destructive commands on a live library, ban public peers, change the
router, overwrite the user's clipboard or exercise every system-provided
service. Clipboard and Finder effects were checked with stand-ins.

The [local gallery](out/MacReview/index.html) contains 265 entries,
237 comparisons and 1,304 light and dark screenshots. WebKit loaded
every entry and image without errors. See the [checked sort menu](out/MacReview/Screenshots/After/menu-sort-dark.png)
and [Transfer Limits panel](out/MacReview/Screenshots/After/edit-limits-light.png).

### Regression checks on the second build

The 48 Swift checks passed. The test bridge served 15 simultaneous private
downloads at 23.97 MiB/s under a 24 MiB/s cap. All files verified. On
loopback, libtorrent 2.1.3.0 exchanged verified payloads over TCP and uTP.
With both IPv4 and IPv6, the uTP connection was marked Holepunch and the
TCP introducer changed from Incoming to Relayed during payload exchange
and back when idle. Tests with the TCP listener off also rejected an
unrelated uTP source port. The build used all 207 inputs in the updated
source manifest. The following section records the earlier build.

## December 24, 2026 — Relay retries, scheduling and the Mac client

The local release in `out/CpsTorrent.app` passed the bundle checks before
and after installation. The existing session stayed open on its previous
build. The measurements below use isolated sessions and sample data unless
marked as observations of that running build.

### Repeated requests to one relay

The previous scheduler could send a second RENDEZVOUS in the same second
that a connection closed while seeding. A successful introduction cleared
the target's previous refusal. A queued or fresh PEX advertisement, or
a direct DHT dial, could then select the same relay again.

- A separate per-torrent record now remembers the target and relay across
  successful connections, hangups, PEX withdrawal and relay reconnects.
  A close after an introduction starts a 30-second wait. A refusal starts
  at 90 seconds. The longer wait wins. Direct connections, reciprocal
  invitations and alternative relays stay eligible.
- Both outbound paths prefer less busy relays with PEX evidence. A relay
  can receive three requests in a rolling five seconds per torrent.
  Without a PEX hint, the limits are one guess per relay per 30 seconds
  and one per torrent per five seconds.
- The seeding regression covers a refusal followed by an independent
  introduction, an immediate hangup and rediscovery. A three-client
  loopback test also used an IPv6 TCP introducer, an IPv4 uTP connection
  and a repeated PEX message on the original TCP connection. No immediate
  repeat went out. The same route became eligible after the wait.
- [BEP 55](https://www.bittorrent.org/beps/bep_0055.html) defines
  `NotConnected` as a missing connection between the relay and target.
  The earlier history did not establish why the uTP session ended.
  History now distinguishes DHT guesses from PEX referrals and records
  remote EOF when observed.

The six holepunch suites passed 86 checks, including IPv6, ordering and
simulated packet loss. Separate libtorrent 2.1.3.0 loopback checks verified
the Swift labels over IPv4 and IPv6, including a late introduction, a TCP
introducer exchanging payload, its return to the idle label, and uTP with
the TCP listener disabled. These runs do not establish public NAT success.

### Mac interface and responsiveness

The two-pane library retains the full-height detail tabs. The sidebar has
one native selection, search, tags and sorting. The optional transfer table
is under **View → Layout**. Double-click a peer for its connection details,
requests, capabilities and history. The narrow peer table combines rates
and keeps client, address and connection information visible.

All 45 Swift checks passed. Additional hidden-window runs passed 47 library
and 15 peer-inspector interactions. With an injected focused scene, each
of **Queue Priority**, **Tags**, **Sort By** and **Layout** stayed open
through 12 updates. The previous scene rebuilt commands on all 12 rate
updates. The new scene rebuilt them zero times and published the latest
context on close. The live menu dismissal itself was not reproduced.

The [local gallery](out/MacReview/index.html) contains sample states,
including [peer history](out/MacReview/Screenshots/After/inspect-peer-history-dark.png).
WebKit loaded 264 entries, 237 comparisons and 1,302 images without errors.
It covers app-owned menus and dialogs. System menus and dynamic alternatives
vary with the installed software and torrent state.

The following are medians in milliseconds across three interleaved release
runs of `benchmarks/sidebar_render.swift`. The baseline was the two-pane
interface before the tab and menu optimizations. Each hidden native window
held four transfers, up to 25,390 pieces, 240 files, 80 peers and 12 trackers.
Each tab had one first visit and 20 repeats. Pieces was open at launch,
so its first visit below is a return. Timing includes forced layout and
display and excludes network and disk I/O.

| Detail tab | First before | First after | Repeat before | Repeat after |
|---|---:|---:|---:|---:|
| Overview | 33.3 | 33.4 | 18.3 | 5.4 |
| Files | 161.9 | 52.4 | 151.6 | 10.2 |
| Peers | 175.4 | 63.1 | 162.7 | 7.8 |
| Trackers | 45.2 | 38.5 | 40.6 | 4.0 |
| Pieces | 33.8 | 6.8 | 34.0 | 6.2 |

Initial window time was effectively unchanged at 346.3 vs 347.6 ms.
Switching torrents on Pieces took 10.3 vs 9.4 ms. Busy peer updates took
2.7 vs 2.1 ms. A single piece update took 5.0 vs 6.3 ms and an unrelated
sidebar update took 2.4 vs 2.9 ms. These are local layout timings.

### Runtime and storage

On the running build, the approximately 24-second transfer gap coincided
with a recorded unmount of the download volume. The library suspends
affected transfers when their storage disappears. Separate samples showed
heavy SwiftUI layout work and long bursts of UDP replies on the single
network worker. They did not show the main thread waiting on the torrent
lock. High system load alone does not establish CPU saturation.

- Closing a peer now drains its command queue and wakes the keepalive
  task. In a 300-session churn fixture, retained allocations after about
  2.5 seconds fell from 11,593,056 to 5,200 bytes. Pending heartbeat
  timers fell from 300 to zero. This demonstrates a lifetime problem in
  isolation. The live heap samples cannot assign all memory to it.
- The uTP worker yields between datagrams after a two-millisecond budget.
  With an artificial three-millisecond callback and 64 queued datagrams,
  competing work waited about 3–4 ms instead of 236–239 ms. No datagrams
  were lost. An isolated TCP transfer also resumed after a forced
  2.6-second process pause and verified all 48 MiB.

### Scheduling and discovery

- **Downloading** — In the 50-seed simulation with 4 MiB pieces and a
  32 MiB partial-piece budget, the new allocator used all 50 eligible
  seeds instead of eight. Equal-service throughput went from 3,241 to
  9,942 simulated blocks per second. Eight fast and 42 moderate seeds
  went from 3,580 to 6,849. An unchoke still requires useful pieces and
  available queue, bandwidth and disk capacity to result in a request.
- **Uploading** — Automatic sizing starts with four slots and measures
  the effect of changes. Fixed limits of 1–64 remain available in Network
  settings. The scheduler chooses the highest-ranked regular peers under
  the current budget and rotates an optimistic grant. In 64 simulated
  orderings, utilization for mixed receivers averaged 47.2% with four
  slots and 94.6% with automatic sizing. At a 128 KiB/s cap both reached
  100%. The mixed case increased control messages per round from 0.77
  to 1.72. Contributors' share in the reciprocity case fell from 77.7%
  to 76.7%. The policy is a feedback heuristic. No universal optimum or
  public-swarm speedup is implied.
- **Streaming** — Set a file's priority to **Stream** for rolling deadlines
  based on [libtorrent's approach](https://libtorrent.org/streaming.html).
  Seeking moves the window. Closing the player restores automatic progress.
  A 64 MiB verified loopback run held 7.98–8.01 MiB/s after startup with an
  8 MiB/s limit.
- **DHT** — Separate routing, recent contacts, sampling and metadata work
  counters make the [routing table](https://www.bittorrent.org/beps/bep_0005.html)
  distinct from crawler coverage. The six-hour sampling history now holds
  2,160 contacts at the configured cadence. A single local
  [BEP 51](https://www.bittorrent.org/beps/bep_0051.html) reply with a
  silent first candidate yielded six verified results in six seconds,
  up from one. Public index growth depends on the responding nodes.

### Release checks

The final 12 engine test runs passed 273 checks, including repeated
multithreaded variants and some of the holepunch checks above. The Swift
store and packaged bridge verified concurrent weighted downloads at
23.96 MiB/s under a 24 MiB/s limit. Each of the 128 MiB transport runs
below was checked byte for byte against libtorrent 2.1.3.0 on loopback.
Rates include connection setup through GUI completion.

| Download limit | TCP runs (MiB/s) | uTP runs (MiB/s) |
|---|---:|---:|
| 24 MiB/s | 23.14, 22.92 | 23.03, 22.95 |
| Unlimited | 122.93, 126.98 | 60.01, 55.96 |

The build manifest matched all 206 source entries at build completion.
Later edits to the runtime's `transform.nim` and `private/frame_wait.nim`
are outside this tested bundle.

## December 24, 2026 — Torrent sidebar

The default layout restores the resizable sidebar, full-height detail tabs
and progress ring from b116a55. The sortable transfer table is available
under View → Layout. The two presentations share the queue and selection.

- All 41 Swift checks passed. The mounted-window test checks live speed
  updates, row density, selection and filtering across a layout change.
- The gallery shows 20 sample states including 16 paired comparisons.
  WebKit opened 72 full-resolution captures without errors.
- An isolated AppKit check queried accessibility labels across all five
  tabs and five other sample states. This does not establish that the
  previous live accessibility stack overflow is resolved.
- During concurrent build and preview work, the hidden-window render test
  measured a median of 10.16 ms for a piece-map switch and 2.26 ms for
  busy peer updates. The previous table layout used a smaller detail pane.
  These separate runs are not a controlled comparison.

## December 24, 2026 — Earlier table layout and visual refinement

The standard table uses 48-point rows, with live speeds below filenames
at narrow widths. **View → Filter and Sort → Compact Rows** switches to
28-point rows. A new window defaults to 1180 × 760 points of content.

- All 40 Swift checks passed, including changes to selection, row density
  and available width. The resize test uses a simultaneous download and
  upload and checks that widening the table restores the separate columns.
- The release bundle passed the signature, bridge, document handler,
  magnet handler and icon checks before and after installation.
- In the hidden-window render benchmark, switching maps took 5.49 ms
  median wall time (7.26 ms p95). Updating busy peers took 1.63 ms
  (2.14 ms p95). These measure local layout work with synthetic data.
  They exclude live network and storage latencies.

The updated review covers 103 views, including 100 paired comparisons.
WebKit opened all 670 full-size images in the light and dark gallery.
The windows use sample data and inactive toolbar styling.


## December 24, 2026 — Earlier Mac interface and remote controls

The Mac app now uses a status and tag sidebar, a sortable transfer table
and a resizable details pane. The app’s menu commands, toolbar, contextual
menus and keyboard shortcuts share the current transfer selection. The
toolbar compares visible capabilities and counts. A different transfer
with the same controls can update the table and details without rebuilding
the toolbar. A menu resolves targets when it opens and keeps those IDs
until it closes. Each command rechecks whether its targets are still valid.

The design follows Apple’s guidance for
[Mac apps](https://developer.apple.com/design/human-interface-guidelines/designing-for-macos),
[sidebars](https://developer.apple.com/design/human-interface-guidelines/sidebars),
[tables](https://developer.apple.com/design/human-interface-guidelines/lists-and-tables),
[toolbars](https://developer.apple.com/design/human-interface-guidelines/toolbars) and
[settings](https://developer.apple.com/design/human-interface-guidelines/settings).
See the [keyboard shortcuts](docs/library.md#keyboard-shortcuts) in the user guide.

### Interface checks

- The [Swift tests](tests/gui/test_torrent_library.swift) mounted a native
  window, selected and filtered transfers, changed sort order and checked
  cell updates. They also changed the selection while a nested menu was
  open and checked the targets on the next opening. Synthetic selection
  tests run before the empty integration bridge is attached. Skipped
  Nim dispatch warnings are expected during those isolated tests.
- The [WebKit tests](tests/gui/test_torrent_remote_web.swift) covered
  desktop and phone layouts, search, validation, Escape, pause and lock.
  The native generator tests exercised custom scene commands and lifecycle.
- The screenshot review used sample transfers and isolated windows in
  light and dark appearances. All 1,346 full-resolution images opened in
  WebKit across 269 views and states. The smallest main window used
  800 × 500 points of content. System file pickers, permission prompts
  and live media playback are outside the review.
- The packaged bridge exchanged payloads with libtorrent 2.1.3.0 on
  IPv4 and IPv6 loopback. Swift showed Holepunch on the introduced uTP
  connection and Relayed only during active TCP relay traffic. The
  installed build also passed both address families with the TCP
  listener disabled and uTP introductions enabled.
- The [loopback transfer test](tests/gui/loopback_priorities.py) ran
  15 downloads in an isolated session using the installed bridge.
  Across 95 selection changes it sustained 23.97 MiB/s under a
  24 MiB/s limit. Each priority group received its expected share.
  The test checked downloaded pieces on disk against generated data.
  The measured rate applies to this local test.

### Rendering comparison

Each timing is in milliseconds. CPU is the median main-thread CPU time.
P95 is the 95th percentile of elapsed time through forced layout and
display. Each column uses 600 samples per workload and interface.

| Workload | Previous CPU | New CPU | Previous p95 | New p95 |
| --- | ---: | ---: | ---: | ---: |
| Switch between piece maps | 8.15 | 5.90 | 10.92 | 8.54 |
| Update another transfer’s speed | 2.04 | 1.95 | 3.10 | 2.95 |
| Update the request list | 2.12 | 2.03 | 2.87 | 2.92 |
| Update one piece | 3.30 | 2.49 | 4.67 | 3.52 |
| Update one peer | 1.46 | 1.10 | 2.16 | 1.65 |
| Update 80 peers | 6.60 | 1.82 | 8.28 | 2.46 |

The comparison used Swift 6 release builds on Apple silicon with macOS
27.2.1 and separate 1,200 × 800 hidden windows in one process. A local
comparison harness linked the pre-redesign and current generated views
as separate modules. Both received the same updates from the
[render benchmark](benchmarks/sidebar_render.swift). The order alternated
after every update and reversed at the start of each trial. The first
trial and the first six updates of each workload were excluded.
Ten trials remained. The workload cycled through maps containing
1,924, 2,904, 1,475 and 25,390 pieces. No torrent engine or network
traffic contributed to the timings. They measure view updates only.
System load and CPU scheduling affect absolute times.

Run the current interface benchmark with
`bash tests/gui/run_swift_tests.sh --render`. Use
`bash tests/gui/run_swift_tests.sh` for the Swift suite and
`bash tests/gui/run_remote_tests.sh --web` for the remote page.
The standard benchmark times one build at a time.

## December 24, 2026 — Sidebar selection

The original sidebar drew a rounded background and border over the
native selection. An isolated window with four synthetic transfers
reproduced the double highlight. The initial fix covered a mouse click,
six rate updates, Down Arrow, two selected rows and inactive selection
in both appearances.

The redesigned window moves transfers to a native table. AppKit draws
one selection per row. The [Swift pixel test](tests/gui/test_torrent_library.swift)
checks for transparent top and bottom padding in the progress cell at
1× and 2× in both appearances.

## December 24, 2026 — Download scheduling

The scheduler could mistake a gap waiting for its own next batch of
requests for a slow network. That reduced both the measured delivery rate
and its estimate of the delay to cover. For example, an 8 MiB/s source
with 300 ms of delay needs about 154 outstanding 16 KiB blocks just to
cover the delay. The old queue could settle at nine. The new estimate
uses the first reply as a lower bound, probes after a sustained burst and
respects the peer's request ceiling and local storage and rate limits.

The second problem was ownership of the final blocks. A fast peer could
be idle while slow peers held every remaining request. The client now
offers bounded backup requests in estimated delivery order and reuses
freed capacity after a cancellation. A separate change reuses ranked
piece candidates between small refills. Changes in peer availability or
reopened work invalidate the ranking.

The final change reduces the cost of telling every connected peer about
every verified piece. A uTP peer that already has the piece can receive
up to eight HAVE frames in one write. A peer missing the piece still gets
the announcement immediately. In all cases the client sends ordinary
BitTorrent frames, charges the full byte count and flushes before it
retires interest.

### Control traffic

The engine test used 100 simulated uTP peers and 128 successive verified
pieces. An in-memory stream recorded the bytes sent by the real peer
writer. The test excluded UDP transport, encryption and socket costs.
Each run checked all 115,200 bytes in order. With the app's one-worker
scheduler the median of 40 measurements per case was as follows.

| What the remote peers held | Upload allowance | Writes before → after | Time before → after |
| --- | --- | ---: | ---: |
| All pieces | Unlimited | 12,800 → 1,600 | 4.36 → 1.73 ms |
| All pieces | 16 MiB/s | 12,800 → 1,600 | 6.95 → 1.91 ms |
| No pieces | Unlimited | 12,800 → 12,800 | 4.42 → 4.44 ms |
| No pieces | 16 MiB/s | 12,800 → 12,800 | 6.90 → 5.46 ms |

These are stream writes. Actual network packet counts depend on uTP.
The [pacing suite](https://github.com/gabearro/cps-bittorrent/blob/v1.2.1/tests/bittorrent/test_pacing.nim)
also verifies a writer already waiting for work, plus a queue of 128
requests. It took four writes at 16 MiB/s and 128 at 1 KiB/s. The writer
limits ordinary batches to 10 ms of the tighter bandwidth allowance.

### Tests with the packaged bridge

These runs used generated data, isolated homes and loopback peers.
The [Swift store test](tests/gui/loopback_download_store.swift) used the
packaged bridge, the real session loader and the normal polling and action
paths. It excludes window rendering. To run it again, use
`bash tests/gui/run_swift_tests.sh --download-store "$PWD/out/Swell.app"`.

| Test | Result |
| --- | --- |
| 15 simultaneous downloads with 30 MiB/s at 80% | 23.989 MiB/s verified over 18 seconds after warmup. All 15 progressed through 97 switches between Peers and Pieces. The largest measured backlog was 1.83 seconds of that transfer's share. |
| Five transfers per priority | Each Finish First transfer received 14.12–14.13% of all data, each Normal transfer 4.69–4.72% and each Background transfer 1.17%. The expected shares were 14.12%, 4.71% and 1.18%. |
| Independent libtorrent 2.1.3.0 seed, 128 MiB at the same cap | Three runs per transport gave median rates of 23.01 MiB/s over TCP and 22.96 MiB/s over uTP, from dial to the GUI reporting completion. All six files matched byte for byte. |
| Independent libtorrent seed, 256 MiB, no limit | Across three runs per transport per build, TCP rose from 146.02 to 155.59 MiB/s and uTP from 50.60 to 59.48 MiB/s. All twelve files matched. These short tests include the GUI polling interval and use local filesystem caches. |
| Incoming connections disabled | IPv4 and IPv6 introductions each transferred 3 MiB over uTP. The Swift store showed Holepunch. TCP relay rows switched to Relayed only during payload exchange. |
| External SSD, 512 MiB, two engine clients | Both builds sustained 23.98 MiB/s over the full one-second intervals after the initial burst. Both files matched byte for byte. This measures the capped transfer through the filesystem cache. |

The uncapped test compared the packaged bridge installed before the
scheduler changes with the updated bridge. The synthetic TCP trials
below use the engine directly. The controlled measurements exclude
internet conditions and cannot predict rates for any particular swarm.

During development, 88 offline engine suites, 27 worker-pool suites,
23 GUI suites and the Swift tests passed. After the final writer
adjustment, all 20 targeted engine suites and eight worker-pool suites
passed. The protocol, pacing and peer scheduling suites passed again
under ORC. The CLI separately exercised a 2 MiB/s cap in both directions
and averaged 1.998 MiB/s for each.

### Controlled swarm comparison

The [engine benchmark](https://github.com/gabearro/cps-bittorrent/blob/v1.2.1/docs/development.md#measuring-download-scheduling)
used Nim 2.2.6 release builds with AtomicARC on an Apple M3 Max running
macOS 27.2.1. Both builds used the same driver and runtime dependencies.
The baseline was a snapshot of the working tree before the scheduler
changes. The comparison preceded the uTP announcement change. Runs
alternated build order and timed the first dial through
completion, including hashing and storage. Each run also compared the
saved bytes with the generator. Rates divide payload size by median
elapsed time and exclude duplicate bytes. These controlled TCP tests
measure scheduling under fixed service rates and delays. Public swarm
availability, packet loss and internet routing will change the result.

| Workload | Runs each | Before (s) | After (s) | Before (MiB/s) | After (MiB/s) |
| --- | ---: | ---: | ---: | ---: | ---: |
| 16 MiB, 8 MiB/s at 300 ms | 4 | 30.63 | 3.13 | 0.52 | 5.11 |
| 128 MiB, 8 MiB/s at 180 ms | 3 | 22.84 | 16.59 | 5.60 | 7.72 |
| 32 MiB, 8 MiB/s at 120 ms | 4 | 4.57 | 4.28 | 7.01 | 7.47 |
| 8 MiB, 150 ms, peer allows 32 requests | 4 | 3.06 | 2.74 | 2.61 | 2.92 |
| 96 MiB, 120 ms, peer allows 250 requests | 4 | 4.98 | 4.20 | 19.26 | 22.84 |
| 32 MiB, three peers at 0.5, 8 and 4 MiB/s | 4 | 4.63 | 3.05 | 6.90 | 10.48 |
| 64 MiB, 24 peers plus a fast arrival | 4 | 3.12 | 2.74 | 20.50 | 23.33 |
| 16 MiB, 12 slow peers plus a fast arrival | 4 | 8.12 | 1.85 | 1.97 | 8.63 |
| 8 MiB, 32 slow peers claim all blocks first | 4 | 8.13 | 2.52 | 0.98 | 3.18 |
| 1 MiB, first peer pauses for four seconds | 4 | 5.02 | 1.30 | 0.20 | 0.77 |
| 8 MiB, one slow peer plus a fast arrival | 4 | 0.63 | 0.60 | 12.73 | 13.27 |
| 32 MiB, 30 equal-rate peers | 10 | 1.65 | 1.68 | 19.38 | 19.04 |
| 128 MiB, 30 equal-rate peers | 3 | 6.27 | 6.06 | 20.42 | 21.12 |
| 64 MiB, 100 equal-rate peers | 10 | 2.86 | 2.90 | 22.37 | 22.10 |
| 128 MiB, 100 equal-rate peers | 3 | 5.37 | 5.46 | 23.84 | 23.43 |
| 64 MiB, 4 MiB pieces | 4 | 4.16 | 4.16 | 15.37 | 15.37 |
| 64 MiB, 32 MiB/s at 2 ms | 4 | 2.00 | 2.00 | 31.95 | 31.94 |

In the 12-slow-peer case, the last 10% took 0.26 seconds instead of
6.26 seconds. Median extra payload dropped from 200 to 88 KiB. When a
source paused for four seconds, the backup delivered all 12 missing
blocks without extra payload. Equal-rate swarms were less favorable.
The short 30-peer case and both 100-peer cases lost about 2% in exchange
for the broader scheduling gains. The longer 30-peer test completed
faster, but median extra payload grew from 1.69 to 2.80 MiB.

After the final writer adjustment, three more runs each across eight
workloads confirmed similar results. The 300 ms case took 3.13 seconds,
the mixed-rate case reached 10.43 MiB/s and the 100-peer case reached
22.17 MiB/s. The fast local peer reached 31.95 MiB/s.

The [request benchmark](https://github.com/gabearro/cps-bittorrent/blob/v1.2.1/benchmarks/request_pipeline.nim)
isolated CPU work in repeated four-block refills. With 32,768 equally
available pieces of 256 KiB each, the median time per refill fell from
330 to 7.3 microseconds across 12 runs of 256 refills each. A cold selection
of 250 requests from 100,000 pieces took 609 and 535 microseconds respectively.
The cached ranking has the greatest benefit when availability stays stable.

## December 24, 2026 — TCP listener and introduced uTP peers

These checks used separate sessions, loopback peers and simulated router
replies. They made no changes to the router or the macOS firewall.

| Check | Result |
| --- | --- |
| Save **Accept incoming connections** off, then on | Three cycles released and rebound the TCP port. The pending greeting closed and the running transfer kept its generation. |
| Start the engine with the configured TCP port already occupied | Both IPv4 and IPv6 worked, with and without uTP. There was no private TCP listener or ephemeral fallback. |
| Deliver a SYN before CONNECT | The client sent no STATE before confirmation. Retransmitting a SYN from before a rendezvous did not gain permission. |
| Deliver CONNECT just before disabling incoming connections | The encrypted uTP handshake completed with the original grant. Another swarm on the same socket was rejected. |
| Change Auto-NAT to UDP only | The simulated gateway removed the old grants, requested UDP alone and reported failed cleanup when applicable. |
| Advertise a remapped UDP port while an old TCP lease still exists | The IPv4 tracker received the UDP lease. IPv6 and LAN destinations used the bound UDP port. |
| Start and immediately quit with 15 transfers | Each family passed with uTP on and off. No TCP listener opened. The process shared one uTP socket when enabled. |

The fixture CLI and libtorrent 2.1.3.0 exchanged 3 MiB per run in eight
restricted cases covering both address families, both packet orders and
immediate relay withdrawal on or off. Two runs with normal admission
served as controls. An unrelated UDP port on the seed's IP received no
response during a grant. The normal listener responded to the same probe.

The Swift store also saved the change with a live TCP relay. The process
could bind a second TCP listener to the released port while the original
connection continued to exchange data. The introduced uTP row showed
**Holepunch**. The TCP row changed from **Incoming** to **Relayed** during
payload exchange and back to **Incoming** when idle, without a change of
connection ID. Both IPv4 and IPv6 files matched the seed byte for byte.
These checks exercise client behavior. Internet reachability depends on
the network and firewall outside the test.

The immediate-quit fixture exposed a separate session bug. A shutdown
before the first progress poll saved traffic totals but could leave a
fully verified file at zero pieces in the library. A regression in
`test_torrent_bridge_shutdown` reproduced the problem. The bridge now
saves verified totals after the disk workers finish. Four runs with 15
complete files each and four more with a mix of complete, partial and
empty verified sets preserved the exact piece counts, byte progress,
remaining bytes and restart intent. Partial files included a short final
piece. All data stayed under disposable home directories.

## December 24, 2026 — storage, scheduling and peer connections

These runs used isolated sessions with the native client closed. The
public tests used temporary folders on an external SSD, a read-only DHT,
no port mapping, no saved peers, no local discovery and no web seeds.
Only the original public torrent's info dictionary was used, preserving
its info hash while excluding trackers. Each run ended before completion.

### Public discovery and hole punching

| Torrent and discovery | DHT handshakes / attempts | Queued rendezvous | Matched CONNECT | Declines | Direct wins | Introduced handshakes | Received |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Ubuntu 24.04.5 server, DHT | 105 / 860 | 46 | 0 | 40 | 6 | 0 | 222.3 MiB |
| Ubuntu 24.04.5 server, DHT and PEX | 83 / 488 | 75 | 21 | 47 | 6 | 2 | 194.3 MiB |
| MidnightBSD 4.0 amd64 bootonly, DHT | 1 / 48 | 8 | 0 | 8 | 0 | 0 | 34.0 MiB |

These are the last periodic CLI samples. Attempts include retries. The
relay columns cover the whole transfer. A direct dial can win a race
in which the relay declined. The first Ubuntu run also received one
unsolicited invitation. Both public successes had PEX hints. Across
the three runs the client tried 85 DHT introductions without a hint,
including 31 in the PEX-enabled run. There were 78 declines and no
matched CONNECTs in this subset. The observations show negotiated
coordination and completed handshakes. They cannot establish whether a
specific NAT would have blocked a direct connection.

After adding live direction counts, a four-minute Ubuntu run using DHT
and PEX recorded 67 DHT handshakes in 285 attempts. It queued 68
introductions, received 23 matched CONNECTs and 25 declines, and
recorded 12 direct wins. One confirmed outbound uTP introduction was
visible. No inbound introduction was sampled. None of the 22 unhinted
requests received CONNECT. The last sample showed 226.5 MiB received
and 63 peers, including 46 using uTP.

After tightening the uTP SYN acknowledgment check, a 150-second Ubuntu
run ended with 48 uTP peers and 16 TCP peers. It received 120 MiB.
There were 53 DHT handshakes in 237 attempts, 19 queued rendezvous,
five matched CONNECTs, 10 declines, one invitation and four direct wins.
No introduction completed. Two recent hole-punch attempts closed at
the BitTorrent handshake. The closure history cannot establish why the
remote sockets closed.

The final three-minute Ubuntu run required matching CONNECTs even for
PEX hints. It received 167.3 MiB at a 1 MiB/s cap. The last sample had
41 uTP and 23 TCP peers. There were 33 DHT handshakes in 238 attempts,
17 rendezvous requests, one matched CONNECT, seven declines, eight
direct wins and no completed introductions. None of the eight unhinted
requests received CONNECT. The earlier runs used the attribution rules
in place at the time. The controlled tests below verify the final
inbound label change independently of the public samples.

On MidnightBSD the recent closure history recorded 26 TCP resets and
three closes during the BitTorrent handshake, 12 connection timeouts
and five refusals. The single working connection used uTP. The history
is bounded and does not identify which device caused each reset.

### Holepunch attribution on loopback

The [libtorrent interoperability tests](https://github.com/gabearro/cps-bittorrent/blob/v1.2.1/tests/bittorrent/interop_holepunch.py)
used libtorrent 2.1.3.0 and local IPv4 and IPv6 sockets. Two new cases
reproduced the stuck **Incoming** label twice each before the fix. In one
case the relay sent CONNECT and closed before the client processed the
message. In the other the outgoing dial yielded to an incoming SYN but
its disconnect was still queued. Both handshakes had succeeded.

After the fixes, nine DHT cases with PEX disabled passed ten shuffled
runs each. Each of the 90 transfers verified 1 MiB and checked the
winning transport, source, relay credit and slot cleanup. The cases
include a lost SYN, a delayed handoff past two seconds, relay EOF, a
shared listener, a direct winner and a relay decline. The DHT responder
and TCP relay ran on loopback. This isolates client behavior from public
relay availability and router policy.

The [event ordering suite](https://github.com/gabearro/cps-bittorrent/blob/v1.2.1/tests/bittorrent/test_holepunch_ordering.nim)
also reproduced missed accounting when a valid uTP handshake and a
CONNECT both preceded EOF but remained queued behind other work. It
covers 105 crossed SYN orderings, 16 outgoing handshake orderings,
eight races with an incomplete TCP fallback and one failed extension
write followed by a new connection to the same endpoint. A hybrid test
checks both relay arrival orders against both requested hashes before
and after listener handoff.

One additional failure involved a relay sending CONNECT and immediately
withdrawing the extension before the consumer caught up. The
[socket regression](https://github.com/gabearro/cps-bittorrent/blob/v1.2.1/tests/bittorrent/test_holepunch_client.nim)
now exercises both handshake orders with EOF, withdrawal followed by EOF
and withdrawal on a live relay. A second CONNECT sent after the withdrawal
is ignored. Separate controls reject a stale local extension ID, a banned
sender, private torrents and unnegotiated frames.

An independent inbound peer also matched a PEX hint while the relay
request was pending. Before the fix, a later decline left that peer
credited as a successful introduction. The client now lets the exact
endpoint claim its slot immediately while waiting for CONNECT. The
same checks cover DHT requests without a PEX hint.

The [Swift store test](tests/gui/loopback_peer_store.swift) used the
generated Peers model and a release bridge in a disposable home. With
IPv4 the same connection changed from **Incoming IPv4** to **Holepunch**
after a three-second delay. When CONNECT arrived first, both IPv4 and
IPv6 rows first appeared as **Holepunch**. The TCP introducer went
from **Incoming** to **Relayed** during payload exchange and returned to
**Incoming** while idle. Each session verified 3,145,728 direct bytes.
The test observes the values used to draw the rows without opening
the app or touching its saved session.

In the 32 MiB IPv6 run the relay waited 23 seconds after the first
direct payload and sent CONNECT and its BEP 10 withdrawal together.
The same row changed from **Incoming IPv6** to **Holepunch**. The TCP
peer sent requests for 83 seconds, verified 4,866,048 bytes and returned
to **Incoming IPv6** when idle. The direct file matched byte for byte.

The [uTP restart test](https://github.com/gabearro/cps-bittorrent/blob/v1.2.1/tests/bittorrent/test_utp_stream.nim)
rebound the same UDP port and delivered a delayed STATE, a STATE with
the wrong acknowledgment and finally the valid reply. Before the fix
the first DATA frame acknowledged sequence 26 from the previous session.
The corrected connection acknowledged sequence 527 from the current
one and received the expected payload. The separate low-level test
also checks that rejected replies leave the receive window and activity
clock unchanged through a sequence number wrap. A simultaneous-open
case across the connection ID rollover verified payload on the winner.

On Apple silicon, converting epoch milliseconds directly to a 32-bit
integer saturated the random seed. All 16 fresh test processes generated
the same first connection ID. Converting to a wide integer before
masking produced 16 distinct IDs in a repeat sample. A worker test
checks the initial generator output before any process-local guard.

The client used to wait through an explicit RESET during SYN and report
a generic uTP failure. A loopback target sent a matching RESET during
an eight-second dial. The original code exceeded the test's 1.5-second
deadline. With the fix, the slot was free before the deadline. A silent
target with a 120 ms timeout recorded a different reason. Neither
failure counted as a successful introduction.

### Adaptive cache and rate limits

The [TCP benchmark](https://github.com/gabearro/cps-bittorrent/blob/v1.2.1/benchmarks/loopback_transfer.nim)
compared the engine at `a105a0b` with the revised engine. Both release
builds used Nim 2.2.6, AtomicARC, one CPS worker, two blocking workers,
a 32 MiB shared cache limit and 256 KiB pieces. The seed and downloader
ran in one process. Both files were on the external SSD for the paced
runs. Each file was checked byte for byte and all cache entries, pending
bytes and worker permits were released at shutdown.

| 512 MiB at 8 MiB/s on loopback | Previous | Revised |
| --- | ---: | ---: |
| Elapsed time | 63.80 s | 63.80 s |
| Median of 62 steady intervals | 7.99 MiB/s | 7.99 MiB/s |
| Upload read cache hits | 93.75% | 93.75% |
| Cached payload at completion | 32 MiB | 8 MiB |
| Process peak resident memory | 76.88 MiB | 59.52 MiB |
| Longest gap between 10 ms timer callbacks | 20.44 ms | 14.94 ms |
| CPU time during transfer | 4.10 s | 3.70 s |

Six pairs of uncapped 512 MiB transfers on local temporary storage
had medians of 445.00 and 452.07 MiB/s. Each build ran first in three
pairs. The ranges were 385.73–560.10 and 363.55–531.09 MiB/s. Neither
build was consistently faster. These short runs include the operating
system's file cache and cannot predict public swarm throughput.
A 64 MiB control with caching disabled retained zero bytes and had zero hits.

The [cache traces](https://github.com/gabearro/cps-bittorrent/blob/v1.2.1/benchmarks/cache_reuse.nim) use real
cache lookups with synthetic data on misses. The numbers below count
requested reads, independent of OS caching or physical disk activity.

| Trace with a 16 MiB limit | Previous misses | Revised misses |
| --- | ---: | ---: |
| Revisited data mixed with a scan of another torrent | 146 | 15 |
| Sequential scan | 1,153 | 1,153 |
| Repeated 10 MiB, fresh or after another torrent's scan | 42 | 42 |
| Eight interleaved streams after scattered reads | 8,256 | 965 |
| Two readers in separate halves of 1 MiB pieces | 2,048 | 20 |
| Same transfer revisiting an 8 MiB piece after a 32 MiB scan | 256 | 48 |

The [priority fixture](tests/gui/loopback_priorities.py) now reads HAVE
messages while its seed writes blocks. A blocked write used to delay
the fixture's own verification counter. The scheduler separately bounds
each peer's backlog using time spent waiting for download grants.
With weights 12, 4 and 1 and a shared 2 MiB/s cap, three runs delivered
1.976–1.991 MiB/s verified downloads and 1.997–1.999 MiB/s uploads.
The estimated peak background queue fell from 17.53 s to at most
2.92 s. This estimate includes requested bytes still awaiting a HAVE,
so it also covers partial pieces, hashing, writes and socket buffers.
The final build's eight-second sample delivered 2.005 MiB/s in verified
downloads and 1.998 MiB/s in uploads. The three download shares were
70.82%, 23.35% and 5.84%. The background queue peaked at 2.66 seconds.

### Release checks

The regression runs passed 88 single-thread engine tests under AtomicARC,
27 multithread engine tests, 42 runtime tests, 23 GUI bridge tests, 34
Swift checks and five remote-control checks. Focused repeats covered the
final handoff and labeling changes under ARC, ORC and AtomicARC. The
independent interoperability runs also passed 12 hole-punch cases, two
HTTPS cases and 13 v2 cases.

The installed app passed the bundle checks and strict code signature
verification. Its files matched the tested release by SHA-256. A fresh
IPv4 transfer through the installed bridge verified the Swift Peers
model without launching the native window. The saved session matched
its checksum at shutdown and all 15 torrent paths were present on the
mounted SSD. This checks resume state and file locations without
rehashing the user's data.

## December 23, 2026 — peer discovery and transport

These checks used the macOS app, a separate GUI test profile and the CLI.
The live app continued to run with its saved preferences. Public diagnostics
used temporary directories on the external SSD and separate sessions with
port mapping disabled. No router or firewall changes were made for them.

### MidnightBSD on the public DHT

The original `MidnightBSD-4.0--amd64-bootonly.iso` reached 1,543 verified
pieces (404,307,968 bytes). While it was downloading, the Peers tab showed
three working TCP seeds discovered through DHT, including one over IPv6.
History had eight generic read failures and two timeouts. Its 114 IPv4 and
71 IPv6 nodes belonged to the shared routing table. The swarm estimate
at that moment was two seeds and nine peers from six DHT replies.

For comparison, isolated clients used the same public v1 info dictionary
with a fresh read-only DHT, no trackers, PEX, LSD, cached peers, web seeds
or hole punching, and a 2 MiB/s download cap. These are separate samples
of a changing swarm. They do not measure a controlled speed difference.

| Client and time | Observed outcome |
| --- | --- |
| CPS with socket diagnostics, 98 seconds | 21 peer attempts, 2 successful handshakes, 15 TCP handshake resets, 2 TCP connect timeouts, 1 refusal and 1 uTP handshake timeout. Received 29.5 MiB. |
| libtorrent 2.1.3.0, 104 seconds | 23 known peers, 4 payload peers, 44,187,648 verified bytes. Disconnect alerts included resets on 14 endpoints and timeouts on 15. The groups overlap. |
| CPS with the revised TCP fallback, 149 seconds | 43 attempts, 3 successful handshakes and 63.8 MiB received. The other attempts ended in 24 TCP handshake resets, 2 early closes, 7 connection timeouts and 7 refusals. One established uTP connection closed later. |

Attempts include retries. The operating system reports a reset without
identifying who caused it. These results cannot recover the reasons for
the original eight failures. **Peers → History** now gives the discovery
source, transport, stage and socket error. The CLI's `--peer-stats` reports
aggregate counts. A transport fallback on the same dial counts once.
The [DHT protocol](https://www.bittorrent.org/beps/bep_0005.html)
distinguishes routing contacts from advertised peer addresses.

The client used to request the swarm estimate on the initial lookup.
[Libtorrent's peer store](https://raw.githubusercontent.com/arvidn/libtorrent/RC_2_0/src/kademlia/dht_storage.cpp)
can respond with just the two filters when scraping. A loopback test now
verifies that the first request gets addresses and the next scheduled
refresh gets the estimate. The client can queue useful replies before a
silent sibling times out. With one fast node, one delayed node and one
silent node, median first admission in three local runs per version went
from 1,521 ms to 17 ms. The full round kept its original deadline and
three-query budget. If the torrent lock is busy, delivery can wait until
the next response or the end of the round.

In the next 105-second MidnightBSD sample the first lookup returned 19
peer addresses and the first successful handshake appeared at 7.7 seconds.
The preceding 149-second run had zero addresses in the first lookup and
its first successful handshake appeared at 16.3 seconds. The 105-second
run received 37.4 MiB. A retry wave was still in progress at shutdown.
In the isolated GUI, the peer-history fixture reported two DHT attempts,
one handshake and one TCP reset during the BitTorrent handshake. The
working endpoint stayed connected. A separate local uTP peer finished
encryption negotiation and withheld its greeting for 15 seconds. The
revised client recovered on TCP with fresh negotiation and retained the
same slot, encryption requirement and attempt count.

### Discovery and tracker exchange

- The [DHT indexing fixture](tests/gui/loopback_dht_index.py) returned
  public and private hashes. Search showed the public name only. A partial
  hash matched it while indexing was paused. Fetch File List obtained
  metadata without announcing. After Add Magnet, the app reached Seeding
  at 49 of 49 pieces. The independent file check matched 3,146,045 bytes.
- The [Ubuntu 24.04.5 server image](https://releases.ubuntu.com/24.04/)
  ran for five minutes in a separate GUI profile. Both original trackers
  worked and up to 52 peers were connected simultaneously. No observed
  peer advertised `lt_tex`. There were zero negotiated sessions, updates
  or suggestions. The installed libtorrent binding also lacked that
  announcement in its extension handshake.
- A separate [BEP 28 peer](tests/gui/loopback_tex.py) used the same Ubuntu
  hash and a different tracker list. The local torrent began with the
  IPv6 tracker only. One peer advertised and negotiated TEX. The two
  sides used extension IDs 47 and 4 and exchanged one message each. CPS
  sent one URL and received two. It accepted the missing Ubuntu HTTPS
  tracker and rejected a loopback address. The rejected server saw zero
  requests. **Trackers** showed **Peer Exchange**, the contributing peer,
  timestamp and rejection reason. The real Ubuntu tracker returned a
  successful announce in about two seconds. This proves controlled exchange
  and a real tracker response. A public swarm peer offering a URL remains
  unverified.
- In isolated **Settings → BitTorrent**, saving changes to BEP 51 replies,
  BEP 24 hints and tracker exchange updated the test session. The controls
  retain per-transfer overrides. The private torrent tests check that
  discovery and exchange stay disabled.
- Two local listeners exercised [BEP 14](https://www.bittorrent.org/beps/bep_0014.html)
  framing, retries, dispatch and live disable and re-enable. The dispatcher
  uses IPv4 multicast. A second physical LAN host was unavailable. The
  trackerless seeding fixture retained a PEX contact, admitted a downloader
  through it and recovered after contact loss.

### Hole punching and handshakes

The [relay fixture](tests/gui/loopback_holepunch.py) paired the GUI with
libtorrent 2.1.3.0. With Auto-NAT off, an incoming IPv6 uTP peer advertised
hole punching. It stayed **Incoming** until the matching
[BEP 55](https://www.bittorrent.org/beps/bep_0055.html) introduction
arrived 23 seconds later. The same row changed to **Holepunch**. The
inspector identified the introducer, the history recorded the match and
the active count became one. The TCP introducer showed **Relayed** during
payload transfer and reverted to its ordinary label when idle.

One long GUI run hit the test deadline at 1,829 of 2,048 pieces. A CLI
repeat verified the full 33,554,432 direct bytes and 4,947,968 TCP payload
bytes. These tests use loopback and cannot establish the success rate on
arbitrary NATs. A separate introduction arriving before the uTP SYN
previously transferred data without attribution. With `--introduce-first`,
both IPv4 and IPv6 CLI runs verified 3,145,728 direct bytes and recorded
one success in one attempt. A direct, unintroduced connection retains its
original direction.

A separate regression reproduced an encrypted negotiation consuming part
of the following BitTorrent greeting. Tests split the first 1, 20 or 68
greeting bytes across the negotiation boundary, including a real TCP and
uTP transfer. Invalid greetings stay in peer history. The old protocol
length error alone cannot identify its cause on a particular peer.

### Transport and scheduler measurements

The `utp_burst` benchmark transfers two 8 MiB streams on loopback. The
comparison below keeps receive buffering and ACK coalescing fixed. It
changes the [BEP 29](https://www.bittorrent.org/beps/bep_0029.html)
delay calculation, loss detection, selective acknowledgments and retries.
Figures are medians from alternating runs.

| Scenario | Pairs | Before | After |
| --- | ---: | ---: | ---: |
| No induced loss | 8 | 251 ms | 256.5 ms |
| Drop three packets after 1 MiB | 6 | 1,084 ms | 220 ms |
| Drop the last three or six packets | 7 | 984 ms | 984 ms |
| Receiver clock 120 s ahead | 6 | 456 ms | 269 ms |
| Receiver clock 120 s behind | 6 | 467 ms | 251.5 ms |

Midstream retransmissions fell from 756 to 3. Clean timing varied with
system load. Separate tests exercised lost DATA and FIN after write and
close, sequence wrap, an idle reply, duplicate ACKs, a zero window and a
long loss-free interval. The request scheduler returned the same rate
(32 blocks/s) and request target (12) with delayed event processing as
with immediate delivery. Tests also covered an individual overdue block
while other requests progressed, a protected rotation candidate and a
two-slot rendezvous with an intervening ordinary dial.

The `peer_control` benchmark measured the writer on a single scheduler
worker with an in-memory sink. Six balanced runs compared individual
writes, an initial batch implementation and the final writer. Timings
include queueing, serialization and writing. They exclude the network.

| Frames queued | Original ns/frame | Initial batch ns/frame | Final ns/frame | Final writes |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 1,169.5 | 1,198.5 | 802.5 | 1 |
| 8 | 840 | 236.5 | 179 | 1 |
| 32 | 767.5 | 122.5 | 110.5 | 1 |
| 64 | 767 | 116 | 102.5 | 2 |

With an unlimited transfer limiter and parent attached, nine alternating
pairs gave 1,275 to 894 ns for single frames and 125 to 118 ns per frame
at 32. The writer picks up only fixed-size controls already queued, keeps
payload and extension boundaries and checks the bandwidth budget before
writing. Failed writes leave the transmitted-byte counter unchanged.

A shutdown stall in the control-message benchmark left the main thread in
`pthread_join` and a worker in `kevent`. The runtime now synchronizes the
shutdown wake with the existing parking counter. The original implementation
missed 55 of 12,000 forced races. The fix missed zero and survived 8,000
real selector shutdowns. The bounded regression passed under ARC, ORC and
AtomicARC.

## December 23, 2026 — earlier application checks

These are local development checks on Apple silicon with macOS 27, Nim
2.2.6 and Swift 6. The app uses AtomicARC, the process allocator and one
CPS scheduler worker. The GUI checks used a separate build with a private
session directory and test preferences. The regular library remained
closed. The tests compared its session checksum before and after each
live transfer. The final `out/CpsTorrent.app` matched the staged release
byte for byte. Strict signature verification and the app bundle tests
passed for the executable, bridge, torrent and magnet handlers, and ten
icon representations. The bundle is ad hoc signed for local use.

### Transfer and GUI results

| Check | Result |
| --- | --- |
| Drive recovery | Mounted two disposable APFS images in turn with the same name and different volume IDs. After ejecting the original, the active and queued transfers waited. The second image never acquired a download folder. On return the original resumed at 256 of 1,024 pieces, the queue kept its order and the manually paused transfer stayed paused. |
| Ubuntu 24.04.4 Desktop and Raspberry Pi OS Trixie | Four local peers served 192 Ubuntu pieces (48 MiB) and 36 Pi OS pieces (36 MiB) from verified, existing downloads. The clients used the real info dictionaries. Trackers and discovery were disabled. The GUI announced and saved exactly 192 and 36 verified pieces. Every received byte matched the source. |
| Optimistic verification | In one GUI run, 31 of 192 Ubuntu pieces and 16 of 36 Pi OS pieces passed peer agreement, the full hash and storage. The map showed recent amber outlines, teal completions and active requests. No checks stayed pending or failed. Sample traffic was 93 and 48 additional block requests. The counts depend on timing. |
| End of available data | All four peers observed `interested` and later `not interested`. Request depth fell to zero. The Overview explained that the connected peers lacked the remaining pieces even while the speed estimate was still decaying. |
| Hybrid creation and seeding | Created a torrent from a read-only 4,103,948-byte file. Adding it paused took a 14-row library to 15. After resume the GUI verified 251 pieces. Libtorrent downloaded and checked the entire file independently through BTIH and BTMH magnets. The GUI reported 8,207,896 uploaded bytes and a ratio of 2.00. The original's inode, permissions, timestamps and contents stayed unchanged. |
| Partial playback | Played a 32 MiB WAV while downloading from two local peers. Sought forward to 4m19s and back to 2m12s, observed playback advance after each seek and compared the finished file byte for byte. Closing the player released its scheduling preference. |
| Queue and library | Verified Finish First preemption and seed admission with a full download queue. A one-minute seeding goal paused once and manual resume continued sharing. Switched transfers on Pieces, followed Next active to the correct file, resized the window and reopened it from the menu bar. |
| Shared bandwidth | Three read-only GUI seeds served one libtorrent peer each. With a 1 MiB/s cap the old scheduler sent 45.67%, 41.29% and 13.05% of payload bytes to Finish First, Normal and Background. The corrected scheduler delivered 70.66%, 23.49% and 5.85%, totaling 0.999 MiB/s. These are 16-second samples after 4 MiB of warmup. The targets are 12/17, 4/17 and 1/17 when all three lanes have demand. |
| Piece navigation | Jumped to piece 27 of 384 during those uploads. Right, Down and Left moved to 28, 60 and 59 in a 32-column grid. The inspector and accessibility value agreed. The grid also responded to the accessible Increment action. |
| Folder changes | Moved six transfers together, including three paused, and checked 9,000,000 bytes and 141 pieces across restart. The location confirmation stayed visible. Failed copies and failed session saves left originals in place. A separate cross-volume test rejected a mismatched read-only seed before accepting the matching copy. |
| Read-only folders | The new seed reopened with the same ratio and 251 verified pieces. Locate Existing Files offered only the verification option. Changing a single Add destination left the Settings default unchanged. Cancel returned to the original sheet with its controls visible. |
| Sources and edits | Watched-folder filters, two scans, a restart and an eight-item batch with a duplicate left 14 unique rows. The seven new rows had the requested tags, speed caps and seed goals. No files were downloaded for paused imports. RSS and Atom checks used local responses. |
| Invalid source recovery | With 15 existing rows, watched two files using a name filter, a tag and paused imports. The valid file appeared, the malformed one produced a retry message, and replacing it with a good file at the same path brought the count to 17. Check Now left the count unchanged. Both new rows had the requested tag and no downloaded data. |
| Bandwidth in both directions | The [loopback regression](tests/gui/loopback_priorities.py) ran the CLI with three private torrents, one peer each, under a 2 MiB/s cap. Verified downloads totaled 1.997 MiB/s with shares of 70.82%, 23.35% and 5.84%. Uploads totaled 1.999 MiB/s with shares of 70.61%, 23.44% and 5.96%. Each measurement lasted eight seconds after at least 6 MiB of warmup. The fixture checked the transferred bytes after shutdown. |
| Live queue and GUI bandwidth | Started the three private transfers with one download slot. The second row showed Queued, Paused and Queued as expected, with matching diagnoses. Raised the limit to three in Settings. GUI downloads totaled 1.996 MiB/s with shares of 70.82%, 23.35% and 5.84%. The sidebar, Overview and Pieces all reported 22.1% for the middle transfer, with 85 of 384 verified pieces. |
| External SSD | Repeated the 84 MiB Linux transfer with the CLI writing to a temporary folder on exFAT. A second fixture verified 3,994,086 bytes across 104 web-seed ranges, 44 files and one boundary fragment. The GUI transfer used APFS because the test bundle needed separate removable-drive authorization. |

These Linux runs cover real metadata and verified subsets of the images.
They do not measure internet performance. The drive test used real macOS
mount and eject events on disk images. The physical SSD stayed connected.
System notification delivery was simulated. No live firewall or router changes
were needed for these checks.

Two independent read-only scans of the four Linux transfers on the
external SSD found the same 13,989 verified pieces, totaling
6,494,388,224 bytes. Each count matched the saved library. Raspberry Pi OS
had 566 of 1,924, Arch Linux 2,389 of 2,904, Linux Mint 958 of 1,475
and Ubuntu 10,076 of 25,390. The normal session file's checksum stayed
unchanged throughout the tests.
The client also restored the existing four-row session twice in memory.
The saved paths, queue settings, progress and network preferences survived
both reads. The test did not start transfers or open the live listener.

### Storage measurements

The [fast resume benchmark](https://github.com/gabearro/cps-bittorrent/blob/v1.2.1/benchmarks/fast_resume.nim)
uses 16 files with 512 pieces totaling 128 MiB. On APFS, the first check
hashed 128 MiB. Two clean restarts reused all 512 pieces in 2.4 ms and
1.6 ms. Replacing one file or editing it and restoring its modification
time each rehashed 8 MiB and reused 480 pieces. On the external exFAT
volume the client reported coarse timestamps and verified all 128 MiB
every time. The
final unchanged scan there took 157 ms, immediately after the first
scan with no attempt to flush the operating system's file cache.

On that same SSD, writing a 256 KiB block at offset 2 MiB in a new 128 MiB
file previously allocated the full file. With deferred sizing the same
write allocated 2.25 MiB. An early write near the end can still allocate
most of a file. This is separate from resume verification.

A repeat run caught a false replacement error on exFAT. Both the path and
the open file received a new ID at writeback. Forcing a sync reproduced
the change with caching enabled and disabled. Both now continue writing.
Replacing the file under an open descriptor still stops the write and
leaves the replacement intact. The four-peer Linux test then passed on
the SSD with all 228 pieces and all four source files in the library
untouched.

Six concurrent storage workers completed 720 open, write, read and close
cycles with a shared three-slot handle cache. The test measured three
retained handles at the barrier and zero after close. Each active worker
may also open one transient payload handle. With 600 synthetic transfers
under a 4,096 descriptor limit, idle peer slots rotated and the last
transfer received a slot. Connected and pending sockets stayed charged.

### State and interoperability checks

- Three files sharing piece boundaries on an APFS test image showed 100%,
  22.8% and 0% in Files and 25% overall, both before and after a volume
  swap. Independent verification found the same 4 MiB and 256 piece
  hashes on return. No payload was created for the queued or manually
  paused transfer. Older records without selection counters initially
  understated space needs by 20 MiB until both inactive transfers were
  inspected. The restore tests cover full, skipped, mixed and magnet
  selections, including a known zero-byte selection.
- After the fix, a cold start with the other image already mounted showed
  **Different drive** before any row was selected. The panel counted
  26,374,204 more bytes (25.2 MiB) across the three transfers and listed
  a fourth magnet as missing a size. No download directory appeared on
  the other image. With the panel still open, reconnecting the original
  changed it to 179.7 MiB free and up to 154.6 MiB after downloads.
  Checking the session and all 256 original hashes again passed. Both
  images were ejected after the test.
- An in-memory test advanced the save deadline five times for 20 paused
  transfers. It queued zero snapshots. A connected client with only speed
  and peer changes also queued zero. Separate changes to payload counters,
  verified pieces and allocated bytes each triggered one snapshot. A
  simulated failed save retried even with no new activity.
- A three-row paused GUI library kept its original file identity and
  contents for over a minute, including while creating a hybrid torrent.
  The first review still offered **Add Seed** after choosing a second
  source. No payload file changed during review.
- After downloading, 356 pieces were acknowledged before the local peers
  disconnected. Another piece finished before the disk check of the test
  result. All 357 matched the generated bytes. The GUI persisted counts of
  248, 85 and 24. After the disk allocation samples settled, 79 seconds of
  idle graph updates left the library file unchanged. Quit retained the
  same verified counts and both read-only input files.
- After restart the selected row showed 85 of 384 pieces and 22.1% in
  the sidebar and Pieces. The 384 cache hits included known missing
  pieces. Another 355 seconds of idle updates left the saved file unchanged.
  Overview, Peers and Trackers explained why a private torrent with no
  tracker needed a direct peer.
- A queued transfer changed its Overview diagnosis in the same response
  as Pause and Resume. Clearing a reached seeding goal also cleared the
  message immediately. The tab-switch test checked that the 250,000-piece
  map was released and only the diagnosis and under 100 other bytes crossed
  back to Swift.
- The Add tests covered a late Finder callback while a different file was
  being reviewed and a second creation started during a read-only review.
  The import tests paired a hybrid file with a v2-only magnet in both orders
  and checked queue order, import receipts and ownership after restart.
- The playback checks requested a range crossing into an unverified piece,
  invalid lengths and offsets, then cancelled another read while it waited
  for the client lock. Only the valid 31-byte read reached the queue.
  The same cases also passed with direct reads. The test identified a
  premature cancellation on the pinned 1.1.1 runtime. The client now
  validates the entire range synchronously before scheduling disk I/O.
- The native player also played an incomplete 32 MiB WAV from a single
  local libtorrent uTP seed at 192 KiB/s. It advanced after seeking to
  4:39, back to 2:18 and rapidly from 5:01 to 1:34. After closing the player,
  the transfer reached Seeding. All 256 piece hashes and a separate
  byte-for-byte comparison matched. The test exposed a stale first frame
  in Files. Regression tests cover the initial frame, partial file boundaries,
  padding, and equal-size pieces changing positions during a recheck.
  At 384 KiB/s the rebuilt app showed 14.1% in both the first Files
  frame and the sidebar. After visiting Peers and Pieces, returning to
  Files matched at 28.1% and 39.8%. Next active selected a partial piece
  with four of eight blocks received and four requests outstanding.
- Libtorrent 2.1.3 passed 13 local v2 and hybrid cases, including metadata
  preview, both transfer directions and encrypted connections. Three
  BEP 55 tests passed five times each. The two direct uTP transfers
  checked 1 MiB byte for byte in each direction. CPS used a 64 KiB receive
  window when downloading. The third used libtorrent as the relay for
  peer exchange and hole punching.
- Linux AMD64 cross-checks of the engine, GUI bridge and CLI passed
  `nim check`. The native app and its playback checks ran on macOS.

The app suite passed 16 Nim programs and its CLI harness with both the
matching workspace and the older pinned dependencies. The pinned-engine
run skips capabilities that version lacks. The workspace version passed
all 42 session test groups. The native build requires the matching
generator for its binary playback interface. All 26 Swift test groups
and 16 native generator runs passed.

The supporting runtime passed 22 test programs. A separate matrix ran
41 programs each under ARC, ORC and AtomicARC. It covered scheduler
fairness, I/O, cancellation, work distribution and shutdown. An additional
AtomicARC lock-free stress test brought that matrix to 124 passing runs.

The engine's worker-pool suite passed 16 programs.
The 66 engine programs passed under ARC, ORC and AtomicARC
for 198 runs. A separate 66-program ORC run used the pinned runtime
1.1.1 and TLS 1.0.2. The DHT test covered failed cache writes and retries,
query permit pressure and shutdown with multiple transfers. The
generated developer reference covers all 488 exported callables.

### Engine measurements

The [TCP benchmark](https://github.com/gabearro/cps-bittorrent/blob/v1.2.1/benchmarks/loopback_transfer.nim)
ran a seeder and downloader on one scheduler worker with the disk pipeline
enabled. Profiling found byte-at-a-time copies of cached uploads. Across
five alternating pairs of 128 MiB transfers, replacing just those two
copies with bulk copies raised median throughput from 227.71 to
344.05 MiB/s. Moving decoded messages into peer events and simplifying
the upload enqueue brought a separate nine-pair comparison from 345.29
to 358.15 MiB/s. All downloads matched byte for byte. These rates vary
with local system load and include neither source generation nor the
independent comparison after completion.

The [uTP benchmark](https://github.com/gabearro/cps-bittorrent/blob/v1.2.1/benchmarks/utp_backpressure.nim)
sends 8 MiB, pauses the reader for 500 ms and then reads 4 KiB at a time.
The median of three interleaved runs fell from 10,055 ms at `2c3c9ec` to
643 ms, including the pause. The new sender was still waiting at 500 ms
in every run. The old sender had already finished twice. All six copies
matched the source.

With the background write queue, a 1 ms timer had a longest gap of
1.98 ms while committing 16 MiB to one file and 2.09 ms across 256
files in a separate run. This measures scheduler responsiveness.

These are medians of five release runs of [candidate selection](https://github.com/gabearro/cps-bittorrent/blob/v1.2.1/benchmarks/candidate_index.nim)
and [piece allocation](https://github.com/gabearro/cps-bittorrent/blob/v1.2.1/benchmarks/piece_allocation.nim).
The machine was also compiling tests. Each comparison uses the same
fixture for both implementations.

| Unassigned pieces out of 100,000 | Linear scan | Candidate index |
| ---: | ---: | ---: |
| 100,000 | 2,025 µs | 1,075 µs |
| 10,000 | 1,401 µs | 335 µs |
| 1,000 | 983 µs | 53 µs |
| 100 | 1,085 µs | 34 µs |

With 50,000 one-MiB pieces, initial Nim heap use fell from 84,288,288
bytes with all block tables expanded to 6,688,288 bytes with on-demand
allocation. Activating 128 pieces brought the latter to 6,886,944 bytes.
This measures piece tracking alone.

For 32 interrupted two-MiB pieces, one received 16 KiB block per piece
retained 512 KiB of payload and 823,840 bytes including tables. After
2,048 interruptions, the idle partial buffer retained 8 MiB of payload
and 13,189,120 bytes including tables. These measurements exclude active
network requests, queue buffers and temporary data for hash checks.

### GUI measurements

The [Files benchmark](benchmarks/file_samples.nim) replaces one verified
piece with another at each step. The table shows median times per sample
from five release runs of 100 steps on a 250,003-piece layout. Each result
was compared with the full map. Measurements exclude UI rendering and the
initial scan used to build the bitfield. A single-file transfer uses its
verified byte counter directly.

| Files | Full piece map | Updated bitfield | Unchanged membership |
| ---: | ---: | ---: | ---: |
| 24 | 4,045 µs | 14.4 µs | 0.11 µs |
| 10,000 | 4,117 µs | 1,073 µs | 17.9 µs |

The [peer bitfield benchmark](https://github.com/gabearro/cps-bittorrent/blob/v1.2.1/benchmarks/verified_bitfield.nim)
measured 512 independent snapshots of 100,003 pieces. Median time fell
from 131 ms to 0.18 ms. The initial scan took 0.29 ms. The snapshot tests
checked that later changes leave queued bytes and spare bits intact.

The [bridge benchmark](benchmarks/library_patch.nim) ran five times
interleaved with an earlier implementation on this Mac. The median time
to serialize a library of 10,000 paused transfers fell from 104.7 ms
to 17.9 ms. The snapshot grew from 6,927,163 to 7,127,163 bytes. Restore
time excluding JSON parsing was 52 ms before and 57 ms after. A separate
five-run check including the drive capacity field took 23.5 ms to save
and 81 ms to restore while other tests were compiling. Processing 500
unchanged seeds took a median 364 µs with no patch. The table uses this
later build.

| Workload | Full library | Changed rows only |
| --- | ---: | ---: |
| Encode an update to one of 500 transfers | 6.47 ms, 798,362 bytes | 18 µs, 1,721 bytes |
| Encode eight new rows with 10,000 already present | 133 ms, 16,399,355 bytes | 88 µs, 12,733 bytes |
| Apply one update to 500 transfers in Swift | 16.6 ms, 756,786 bytes | 65 µs, 1,566 bytes |
| Apply eight additions to 10,000 transfers in Swift | 330 ms, 15,209,901 bytes | 707 µs, 12,169 bytes |

The [Swift benchmark](benchmarks/library_decode.swift) builds a separate
fixture, so its payload sizes differ. Sorting a changed, filtered
10,000-row library by speed took 1.69 ms. Reusing the unchanged result
took 208 ns. Decoding the sidebar strip for a million pieces took 19.3 µs.
These measurements exclude rendering and disk I/O.

## Earlier baseline

The initial workspace checks passed 200 runtime executions, 125 BitTorrent
executions and 16 GUI generator executions. These counts include repeated
suites under different memory managers or threading configurations.
The app also passed ten Nim test programs, its CLI harness and 11 Swift
test groups. For the protocol package, all 38 offline and loopback suites
also passed with the pinned CPS runtime 1.1.1 and TLS 1.0.2.
The ten application programs, CLI harness and 11 Swift groups also passed
with the app's pinned 1.0.0 dependencies. The legacy runtime lacks read-only
discovery and the port overrides for local router fixtures, so those
cases run only with the matching checkout. Swift 6 accepted the older generator's
output with a main-actor warning in its shutdown code. The packaged build
uses the workspace generator and compiled without that warning.
Linux AMD64 verification was limited to compiler checks of the runtime,
protocol client and CLI.

### Earlier fixes and checks

| Area | Symptom reproduced | Regression coverage |
| --- | --- | --- |
| Runtime | Loading a torrent could crash after a worker returned a managed value. Cancellation could lose a lock or a queued message. | Worker lifetime, permit handoff, channel cancellation and shutdown tests in `cps-runtime` |
| Timers and continuations | Timeouts retained stopped listeners. A parser exception after suspension could leave the caller waiting indefinitely. | Timer, lock-free callback, CPS exception and nested cleanup tests |
| Discovery | Sequential DNS attempts stalled bootstrapping. An unreachable address could delay a working tracker. | CPS DNS and macOS fallback tests, loopback DHT bootstrap, IPv4/IPv6 tracker timing and address tests |
| Scheduling | Pending dials exceeded the peer cap. Idle sockets held bandwidth. Disconnects and cancelled uploads left work outstanding. | Peer queue, pacing, metadata scheduler, unchoke and transfer tests in `cps-bittorrent` |
| Web seeds | A closed keep-alive socket could strand a request on the published runtime. A second range could start before the cleanup callback for the first one ran. | Stale connection, multi-file range, cancellation, reuse and response framing tests |
| Storage | Skipping a file could still allocate it in full. Disk work delayed other transfers. An interrupted scan could overwrite a verified snapshot. | Lifecycle and storage tests plus the SSD checks below |
| Library | Settings drafts leaked into saved state. Slow shutdown could lose removals. A single changing row caused a full library refresh. | [Session tests](tests/gui/test_torrent_session.nim), [save failures](tests/gui/test_torrent_atomic_save.nim), [shutdown](tests/gui/test_torrent_bridge_shutdown.nim), [Swift bridge and views](tests/gui/test_torrent_library.swift) |
| Piece display | Optimistic checks could start and finish between samples. A percentage bar lost the positions of completed pieces. | [Ordered regions and bitsets](tests/gui/test_torrent_piece_strip.nim), [coalesced updates and pause on quit](tests/gui/test_torrent_session.nim), [native pixel checks](tests/gui/test_torrent_library.swift) |
| Process limits | With 255 descriptors open under a 256-file limit, the library could no longer be saved. | [Process limits and peer budgets](tests/gui/test_torrent_descriptors.nim), including constrained and overlapping transfers |
| Port mapping | Gateway selection guessed the wrong address. A partial mapping could look complete. | [Router checks and live status](tests/gui/test_torrent_port_mapping.nim) plus the runtime's discovery, HTTP and lease tests |
| Hole punching | Short success messages, changed extension IDs and overlapping uTP attempts could prevent a connection. A responder could show one success from zero attempts. | BitTorrent extension, relay, peer queue, uTP, Swift and libtorrent tests |
| Private magnets | Peers found before metadata verification could remain queued or keep dialing after private status became known. | Metadata and shared-listener tests check that retiring a peer cancels its dial, preserves another transfer's dial to the same endpoint and ignores late disconnects |

### Piece display

- Two local TCP peers sent 3,328 blocks to an isolated GUI library. The
  grid showed two amber outlines at once with zero checks pending, and
  the matching sidebar ticks were visible even with another row selected.
  At the end, 169 standard and 29 optimistic pieces matched all 198
  complete pieces independently read from disk. Six partial pieces
  disappeared on pause. The verified positions remained.
- A second, paused transfer held three disjoint runs of 256 verified
  pieces out of 1,536. The sidebar showed the three runs on launch,
  before selection. The Pieces tab reported 768 of 1,536 verified.
- In another live transfer, two local peers sent 2,048 blocks across a
  1,924-piece torrent. The grid showed 105 standard and 16 optimistic
  pieces verified. Pausing and immediately quitting preserved all 121
  positions. They matched every complete piece on disk. On relaunch,
  the sidebar and grid showed 6.3% with no pending or partial pieces.
- A read-only check of four partially downloaded Linux images on an
  external SSD found 13,989 verified pieces. For each file, the live
  region counters, full grid and restored bitset agreed across every
  sidebar column. A separate GUI library loaded just the four maps
  and showed the same counts, including 10,076 of 25,390 for Ubuntu.
  With the scrollbar visible, the rebuilt grid fit 68 complete columns
  at the tested width. The final row matched all 26 remaining positions.
- The Swift tests render both canvases at 1× and 2× and inspect the
  pixels of pending, recently verified and older pieces. They check
  that a sparse first or last column survives rounded clipping, the grid
  leaves room for the scrollbar and a single pending piece remains
  visible in an otherwise complete summary bar. The bridge tests
  expire the two-second highlights with a monotonic clock,
  discard transient states when the worker fails and accept a final
  pause snapshot after UI polling has stopped.

### Download folder changes and live settings

- The updated app passed 13 Nim programs, the CLI checks and 15 Swift groups.
  The BitTorrent suite passed 39 offline and loopback programs with each of
  ARC, ORC and AtomicARC, plus 12 worker-pool runs.
- On macOS, the confirmation following the folder picker lost its contents
  during presentation. A window-owned sheet now stays open through library
  updates and menu dismissal. Tested **Move Data**, **Use Existing Folder**,
  **Choose Again** and **Cancel** from the sidebar and Overview with two
  paused test torrents. Both reopened with two of two pieces verified.
  A release UI check moved another 224 MiB to an external drive. All 112
  files matched their sources byte for byte. Choosing the current folder
  disabled **Move Data** and still allowed a recheck.
- The [relocation test](tests/gui/test_torrent_relocation.nim) exercises
  filesystem cloning and a forced copy, partial files, hidden boundary
  fragments, collisions, cancellation and changed files. The [bridge
  test](tests/gui/test_torrent_location_bridge.nim) moved data from APFS to
  exFAT and back. It checked the drive ID, active and paused state, progress,
  file priorities and a failed session save that had to keep both copies.
- A live disable used the 500 ms process-exit deadline. A local UPnP
  gateway taking 1.65 seconds per reply reproduced both timeouts. With
  separate deadlines, both deletions finished in 3.3 seconds. Saving in
  the GUI showed **Removing mappings…**, then **Mapping off**. Reopening
  Settings showed the saved switch off and the simulator had zero leases.
  Lost-reply tests checked a missing rule, a matching rule and a reassigned
  port. Only the matching rule got a second delete. The GUI remained
  responsive during the five-second timeout and ownership check. Quitting
  during cleanup shortened the remaining wait to about one second.
- Two local peers delivered three duplicate blocks in 256 replies with
  optimistic verification enabled. One piece committed in the background.
  The disabled run had no duplicates. Separate cases covered corrupt data,
  changing file selection and both the four-piece and 16 MiB limits.
- Two TCP peers sent 256 blocks to the release GUI in an isolated session.
  Three duplicate replies matched on piece 46. The map showed 14 green
  pieces and one teal square at index 46. All 15 matched the data on disk.
  Pausing and switching tabs preserved that square and cleared partial data.
  A relaunch kept all 15 verified pieces and reset the per-run markers.
- In the old layout, switching to Pieces with the optimistic summary
  visible raised the minimum window height to 1,175 points. The
  [layout test](tests/gui/test_torrent_library.swift) measures the tab at
  the narrow widths used by the split view. At zero proposed width its
  required height fell from 1,051 to 135 points. Dragging the window down
  to 800 × 500 points of content, cycling through all five tabs and growing
  it again preserved the selected size.

### Port mapping and hole punching

The original macOS client guessed a router ending in `.1`. Both the system
route and SystemConfiguration selected the router ending in `.254`. The
router supported UPnP IGD. Neither TCP nor UDP was mapped on the default
listen port at the initial check. While a network alert was pending, the
GUI's read-only check timed out twice. Once the alert was resolved, the same
build found the router twice. The final app in `out/CpsTorrent.app` also
found it. Automatic mapping stayed off in these isolated GUI sessions.

With permission, two separate tests used unused high ports with no listeners
and 60-second TCP and UDP leases. An HTTP control test checked the SOAP
requests. The native manager then discovered UPnP in 1.98 seconds, received
both grants and removed them on shutdown. Independent router queries checked
the target, port, owner, enabled state and remaining time of each lease,
then verified that all four entries were gone. These measurements establish
local gateway behavior. No public inbound connection was attempted.

A subsequent live disable produced two timeout warnings. Read-only queries
took 1.46 and 1.86 seconds. UDP was already gone, while a TCP rule still
pointed to the same client. After a separate removal of that matching rule,
the updated SOAP decoder recognized the gateway's actual error 714 replies
for both protocols. The delayed and lost-reply tests above used loopback.

Local PCP, NAT-PMP and UPnP fixtures cover an offline start, remapped ports,
refused grants, expiry, short-lease renewal and shutdown during discovery or
a request. A two-router fixture changes the inner port on renewal, rejects
the first replacement upstream rule and accepts the retry. Both leases are
removed on shutdown.

The three-client BEP 55 test uses real TCP connections on loopback. Two
clients and a relay negotiate different extension IDs, exchange peers and
rendezvous messages, then establish a direct uTP connection and verify the
remote peer IDs. A TCP forwarder connects IPv6 and IPv4 loopback so the
per-IP connection limit stays in force. A separate pair of simulated
routers translates both ports, filters early packets and drops the first
eligible SYN in each direction. Both choices of delayed peer completed
a BitTorrent handshake over uTP. These tests also check that the clients
release their connections.

In the packaged app, a loopback TCP relay and two incoming uTP peers
advertised hole punching. The relay sent two identical CONNECT messages
for one of the UDP ports 18.5 seconds after the handshake. The original
build kept all three peers marked **Incoming**. The rebuilt app changed
only the matching peer to **Holepunch**. The overview still showed three
peers and reported one connection from one attempt.

The client tests also cover CONNECT during a handshake, a second SYN
before disconnect cleanup, self-connections, stale invitations and a full
peer list. The final hole punching suite passed 16 consecutive two-worker
runs on each of the optimized workspace build and the pinned runtime.
Keep each exchange in one CPS task, as in the live client. A test that
dispatched each step separately with `runCps` triggered a worker-affinity
error in the pinned 1.1.1 channel implementation. The workspace runtime
shares pending channel operations across workers.

Libtorrent 2.0.11 and 2.1.3 each ran in two roles on loopback using the
clients' normal encryption preferences. As the receiving peer, libtorrent
verified all 64 pieces of a 1 MiB file delivered over direct uTP. The
saved file matched the source byte for byte. As the
relay, libtorrent sent peer exchange and BEP 55 messages to two CPS clients.
They established a direct uTP connection and each counted one successful
attempt. These local tests do not establish reachability from the public
Internet or across two independent residential or carrier-grade NATs.

### GUI and disk checks

- Opened two local torrents through Finder while the Add sheet was visible.
  Cancelling both preserved the library. Verified the default and per-transfer
  folder choices, invalid port handling, Cancel, and persistence after relaunch.
- Exercised search, status filters, sidebar visibility, file priorities, bulk
  changes, pause, recheck, resume and removal confirmation. The three
  loopback fixtures contained 46 files across 216 pieces. Compared every
  downloaded file byte for byte with the source.
- Added a second copy of a paused torrent under another filename. The
  original entry stayed selected and its file list opened without network
  access. Selecting only the first file saved 6,000,021 bytes and one
  29,291-byte fragment. Neither skipped file was created.
- Selected only the last of three files on an exFAT SSD. The two skipped
  files stayed absent. The selected file matched its 3,500,289-byte source.
  A 7,620-byte fragment stored the shared piece boundary. After relaunch
  and selecting all files, the client reused those bytes, removed the
  fragment and finished with exactly 13,600,453 payload bytes downloaded.
- Paused a disk check partway through a previously complete large transfer.
  The prior verified snapshot survived the interruption and relaunch.
  Tests simulated missing or replaced volumes with temporary paths.
  The physical SSD stayed connected.
- Held a local torrent open for 21 seconds with a named pipe. Three
  independent transfers in the packaged app finished and saved their
  paused state in about four seconds. Pausing the blocked start prevented
  a late file read from creating its payload. The [bridge regression
  test](tests/gui/test_torrent_bridge_shutdown.nim) exercises another
  transfer's start, pause and removal while that read is still pending.
  It cancels a second read, delivers a late error and opens four invalid
  files before starting the valid transfer. Repeated the GUI check after
  correcting the status label. The paused entry opened its file list
  without reselection and never created a payload. The automated test
  passed 30 consecutive runs in each of three configurations, using
  workspace debug and release builds and the pinned debug build.

### Public swarm

Used the official [Ubuntu Server 24.04.5 release](https://releases.ubuntu.com/24.04/)
for a complete GUI download. All 15,566 pieces verified. The 4,080,486,400-byte
ISO matched [Ubuntu's SHA-256 list](https://releases.ubuntu.com/24.04/SHA256SUMS).
After the networking changes, a read-only check fed the existing ISO on
the external SSD through the updated piece manager. It accepted 249,054
blocks and verified all 15,566 pieces against the original torrent,
including the final 215,040-byte piece. The SHA-256 still matched.

```text
97f3d7ffb032c3eb3b23d2c8be9cc76e60c2c1f2c0146ba5ba9fe01cafae0fd8  ubuntu-24.04.5-live-server-amd64.iso
```

Repeated with a partial copy and a 12-peer limit, then with magnets for
the same info hash and empty metadata caches. Both tracker hostnames
resolved after enabling the macOS fallback in CPS DNS. The tracker view
showed successful announces. Observed TCP and uTP peers and DHT replies.
Checked the downloaded metadata against the info hash and the reconstructed
files against the same SHA-256. A real network run depends on available
peers and local network policy. These checks are separate from CI.

On the final magnet test, pausing during metadata retrieval retained
the previous totals. Resuming downloaded exactly 16,992,256 bytes for
65 missing pieces including the short last piece. The client also seeded
283.6 MiB while desktop control was unavailable. The new optional pause
setting runs in the transfer worker so it can act independently of the UI.

## Earlier performance measurements

| Workload | Before | After |
| --- | ---: | ---: |
| 64 MiB verified TCP transfer on loopback | 109.43 MiB/s | 141.76 MiB/s |
| Longest scheduler gap during a 16 MiB commit across 256 files | 66.37 ms | 2.09 ms |
| 500 web seed choices after 95,000 of 100,000 pieces verified | 147.73 ms | 0.37 ms |
| GUI web seed transfer of the same selected file on the SSD | 14.19 s | 3.50 s |
| Swift update for one changing row in a 500-transfer library | 529,286 bytes | 1,111 bytes |
| Filtered speed sort after one row changed in 10,000 transfers | 28.79 ms | 0.96 ms |

The TCP comparison used seven runs per release build, alternating the order
and changing only peer payload decoding. Every file passed a byte
comparison. The table shows median throughput. Disk timings are the median longest gap across
three runs with a 1 ms timer. The picker measures elapsed scheduling time
in normal mode with no network or disk work. The GUI web seed comparison
used one timed run per build with 60 ms of response delay, 64 KiB pieces,
a 2 MiB/s cap and a 50 ms file sampling interval. The Swift comparison
uses the generated receiver in release mode. The final build applied a
full library in 5.83 ms and a single row in 0.021 ms, measured as the
median of 31 samples per update type. Sorting times are medians
of 31 samples. Swift timings exclude drawing and I/O. Background load
varied between runs. Public download speed will depend on the swarm.

After the NAT and hole punching changes, a separate release run put both
ends of the loopback transfer on the external SSD. Median throughput was
116.06 MiB/s over five 64 MiB transfers. One 256 MiB transfer reached
149.26 MiB/s. Every file matched the source. Across three 256-file commits
on the SSD, the median longest timer gap was 2.00 ms. Enqueuing and
selecting 200 pending peers took a median of 224 µs over 11 runs.

After bounding the peer event queue, the same local TCP benchmark ran
five times per drive, alternating which drive ran first. Median throughput
for 64 MiB was 234.55 MiB/s on the internal drive and 150.27 MiB/s on
the external SSD. All ten files passed a byte comparison. The median of
three maximum timer gaps during the 256-file SSD test was 2.11 ms.
One earlier transfer timed out under heavy concurrent build load. The
ten completed measurements used the same binary after pausing compilation.
Background load and filesystem cache state varied between test sessions.

With the ordered sidebar enabled, a 250,000-piece torrent sent 3,630 bytes
for one indexed update. The 20-row patch took 591 µs on average over 100
runs. Five hundred unchanged transfers sent zero patch bytes. The release
Swift decoder took a median of 19.75 µs to project a one-million-piece
strip onto 450–550 physical pixels with six recent checks over 1,000
samples. This measures decoding and projection without drawing. These
measurements used a shared development machine during compilation.

## Reproduce locally

Use the [application build and test commands](docs/development.md#tests-and-ci) and
the benchmark sources in `../cps-bittorrent/benchmarks` from matching
checkouts. For the December 23 TCP results, pass `128 --pipeline` to
`benchmarks/loopback_transfer.nim`. The earlier baseline used `64`.
The app and client harnesses generate
their own data. No personal session or public peers are needed. With
dependencies installed, use `nimble --offline test` to skip fetching package
metadata during a local run.

```sh
(cd ../cps-runtime && nimble checkDocs && nimble test && nimble testMms && nimble testMtMms)
(cd ../cps-bittorrent && nimble checkDocs && nimble testMms && nimble testMt)
(cd ../cps-native-gui && nimble testMms)
nimble test
nim c -d:release -o:/tmp/cps-torrent-gui ../cps-native-gui/src/cps/gui/cli.nim
GUI_CLI=/tmp/cps-torrent-gui tests/gui/run_swift_tests.sh
GUI_CLI=/tmp/cps-torrent-gui tests/gui/run_swift_tests.sh --benchmark
nim c -d:release -o:/tmp/cps-library-patch -r benchmarks/library_patch.nim
nim c -d:release -o:/tmp/cps-file-samples -r benchmarks/file_samples.nim
scripts/build_macos.sh
tests/gui/check_bundle.sh
```

To exercise the copy fallback on one drive and the full round trip across
volumes, use a mounted test folder. The bridge creates and removes a unique
temporary directory inside that folder.

```sh
nim c -d:relocationForceCopy -r tests/gui/test_torrent_relocation.nim
CPS_TORRENT_TEST_VOLUME="/Volumes/Test" nim c -r tests/gui/test_torrent_location_bridge.nim
```

With the optional libtorrent 2.x Python bindings installed, run the two
interoperability checks separately.

```sh
(cd ../cps-bittorrent && python3 tests/bittorrent/interop_v2.py)
(cd ../cps-bittorrent && python3 tests/bittorrent/interop_holepunch.py)
```

### Reproduce a live transfer without a public swarm

The [loopback test](tests/gui/loopback_transfer.py) uses the Python 3
standard library. It launches a separate temporary library with automatic
pause enabled, a local tracker and HTTP web seeds. It checks full and
selective transfers, exact response bytes, skipped paths and one shared
piece. The GUI run also checks the saved paused state. The CLI run checks
that its session was left unchanged.

```sh
nim c -d:release -o:/tmp/cps-torrent-cli examples/gui/torrent/cli_debug.nim
python3 tests/gui/loopback_transfer.py --cli /tmp/cps-torrent-cli
python3 tests/gui/loopback_priorities.py --cli /tmp/cps-torrent-cli
python3 tests/gui/loopback_transfer.py --gui
```

Close other copies of the app before the GUI run. Quit the test window
after all three entries show Paused at 100%. The partial selection is
100% selected with 54 of 208 pieces verified. Add `--parent DIRECTORY` to
either command to place its disposable payload folder on another volume.
The temporary library and payloads are removed on exit.

For manual tests use a separate library and a fresh destination. A torrent
and its magnet refer to the same payload. Close the first client before
testing a second one against a copy. Folder reservations are local to the
running application. Keep the hidden boundary fragments with the download
when moving a partially selected torrent.
