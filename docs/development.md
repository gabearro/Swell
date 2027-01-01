# Build and test Swell

Swell uses SwiftUI for the Mac interface and Nim for the bridge to
[CPS BitTorrent](https://github.com/gabearro/cps-bittorrent). Run commands
from the repository root after cloning.

[Install dependencies](#install-dependencies) · [Build and run](#build-and-run) ·
[Package a release](#build-a-distributable-zip) · [Run tests](#tests-and-ci) ·
[Benchmarks](#benchmarks) · [Debug the runtime](#debug-the-torrent-runtime-without-swiftui) ·
[Source layout](#application-structure)

## Requirements

For a source build, use a Mac with Swift 6 from Xcode or Command Line
Tools, Git and the current stable Nim toolchain with Nimble. CI follows
stable Nim. The clean-install commands below were tested with Nim 2.4.4
and Nimble 0.28.1. Older versions of Nimble can fail on revision pins.

For a standard Apple silicon development build, install OpenSSL 3 with
`brew install openssl@3`. The default library path is
`/opt/homebrew/opt/openssl@3/lib`. For a self-contained build, use
the [release steps](#build-a-distributable-zip). Tests also use Python 3.

Keep the [compiler settings](../nim.cfg) for Atomic ARC, threads and
`useMalloc`. The Swift and Nim sides exchange data across threads.

## Install dependencies

```sh
git clone https://github.com/gabearro/Swell.git
cd Swell
nimble install -d -y
nimble setup -y
```

The [lock file](../nimble.lock) pins the runtime, TLS, QUIC, HTTP, BitTorrent
and native GUI libraries by Git revision. Setup writes their paths to
`nimble.paths` on this machine. Repeat both commands after the lock
file changes.

For joint development, [config.nims](../config.nims) prefers any source
trees it finds in adjacent `cps-runtime`, `cps-tls`, `cps-http`, `cps-bittorrent`
and `cps-native-gui` directories. For a build matching CI, use a parent
directory without those checkouts and leave `GUI_CLI` unset.

Swell 1.2.10 pins [CPS BitTorrent 1.2.4](https://github.com/gabearro/cps-bittorrent/releases/tag/v1.2.4).
The engine reads ahead during full file checks and can use spare verification
workers to hash neighboring pieces. The [file verification benchmark](https://github.com/gabearro/cps-bittorrent/blob/v1.2.4/benchmarks/verification_scan.nim)
measures a fresh open and a recheck on a volume you choose. The
[transfer benchmarks](https://github.com/gabearro/cps-bittorrent/blob/v1.2.4/docs/development.md)
cover simultaneous uploads and downloads, seeding and delayed connections.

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
- To regenerate [AppIcon.icns](../examples/gui/torrent/assets/AppIcon.icns)
  after editing the [master image](../examples/gui/torrent/assets/AppIcon.png),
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
in `out/preview/`. The [CI workflow](../.github/workflows/ci.yml) updates
the GitHub prerelease after a successful push build on `master`.
Pull requests produce a downloadable Actions artifact.

The official workflow also downloads a [pinned Sparkle build](../scripts/fetch_sparkle.sh)
and links it into the app. It uses the CI run number for `CFBundleVersion`.
Only the release job receives the `SWELL_SPARKLE_PRIVATE_KEY` Actions secret.
It signs the tested ZIP and generates `appcast.xml`. Before announcing a
build, it downloads the uploaded files again and [checks both signatures](../scripts/verify_preview.swift)
against the [public key](../scripts/sparkle_public_key.txt). A missing or
mismatched key stops publication. Losing the signing key would require
users to install a new trusted build manually.

## Tests and CI

See the [verification report](../VERIFICATION.md) for the GUI and SSD checks,
public Ubuntu transfer, regression coverage and local benchmark results.

For local development checks, start from a checkout without
sibling CPS projects, follow [Install dependencies](#install-dependencies)
and leave `GUI_CLI` unset. This exercises the revisions in `nimble.lock`.
The Nim command includes the offline CLI tests. [CI](../.github/workflows/ci.yml)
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

The optional [Lean policy checks](../tests/formal/README.md) compare Swell's
transfer decisions with independent expectations. Run `nimble testContracts`
with Python 3 and the specified Lean toolchain installed. The probes use
isolated test data and leave the running app and your library alone.

The matching GUI generator advertises support for append updates in request
flag bit 0 and indexed updates in bit 1. New rows can be appended in a batch.
Progress, metadata, seeding goals and tag edits can refresh individual rows.
First loads, removals, changes affecting queue admission and older generators
use full snapshots.

### Mac app tests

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

The quit test uses disposable empty and 15-seed libraries. It opens the
limits panel, switches selection, applies a change and quits inside a
main-queue callback. It checks the restored limit and payloads on relaunch.

With FFmpeg, libx264 and libx265 installed, run
`bash tests/gui/run_swift_tests.sh --playback-store "$PWD/out/Swell.app"`.
This creates three silent MP4 movies and an AVCHD transport stream, then
serves them over loopback.
It checks for decoded video frames before and after a seek during download,
seeding and pause. It also checks the saved file byte for byte and confirms
the transfer stays paused. A substitute for Launch Services exercises
file handoff, real HTTP range reads and seeking, cancellation, fallback,
HEVC compatibility and rejection of changed bytes in a paused file.
The test needs a Mac with HEVC decoding support.

## Benchmarks

Run the optional benchmarks separately.

```sh
nim c -d:release benchmarks/shutdown.nim
benchmarks/shutdown 15 silent
nim c -d:release -r benchmarks/library_patch.nim
nim c -d:release -r benchmarks/file_samples.nim
tests/gui/run_swift_tests.sh --benchmark
tests/gui/run_swift_tests.sh --seeding-store out/Swell.app
tests/gui/run_swift_tests.sh --seeding-store out/Swell.app --download-kib 64 --covered
tests/gui/run_swift_tests.sh --seeding-store out/Swell.app --mixed-receivers 3 --tab overview --seconds 48
```

The seeding benchmark opens the generated SwiftUI library in a hidden
window with a temporary home and 26 private loopback torrents. It staggers
their start times, waits for file checks and peer connections, then measures
process CPU as a percentage of one core, store updates and chart changes.
On supported systems it also reports instructions per second, interrupt
wakeups and the process memory footprint.
The receivers check the contents of every block and measure throughput
independently of the display. Compare builds on the same Mac with the same
workload. Sample timing can put a partial second in either window.

Use `--receivers 0` for idle connections, `--receivers 3` for light demand
or `--gap-ms 25` to saturate the 2 MiB/s upload limit. The default run
lasts 30 seconds after warmup. Set `--seconds 60` for a longer sample.

Use `--download-kib 64` for one paced source and a fresh download. The
sender checks announced pieces against the saved data. Use `--tab peers`
or `--tab overview` to choose the detail pane. The benchmark normally
renders the library offscreen. With `--covered` it suspends library
rendering and checks that the current state returns on reveal. Background
history, alerts, media reads and transfer scheduling remain active.

The library scene starts with rendering suspended until its own AppKit
window becomes visible. Each menu-bar popover and Settings window has a
separate lifetime. A hidden library still drains transfer events and
records chart history. On reveal, apply the latest state before restoring
view observations. The `--covered` case uses the scene's store and window
attachment and checks that chart patches stop and history returns.

Use `--mixed-receivers N` to seed to N of 22 connected peers at a combined
7.3 MiB/s while a second transfer starts 10% complete and downloads at
2 KiB/s. Use at least 40 seconds to see several 16 KiB download blocks.
Vary N to compare a single busy receiver with several sharing the same
bandwidth. The fixture uses TCP over loopback. A public swarm also incurs
discovery, encryption, network latency and transport costs.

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

To measure indexing locally, run
`nim c -r -d:release --threads:on --mm:atomicArc benchmarks/dht_index_throughput.nim`.
The fixture uses six loopback nodes and delayed metadata replies. It
reports verified records, requests, time to first result and shutdown
latency. Real swarms may return duplicate hashes or no reachable peers.

### Scheduling and throughput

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

### Timer samples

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

### Transport and hole punching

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
in [loopback_dht_index.py](../tests/gui/loopback_dht_index.py) and
[loopback_tex.py](../tests/gui/loopback_tex.py). Both use a separate QA
session with port mapping disabled.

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

[Swell](../README.md) · [User guide](README.md)
