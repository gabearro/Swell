# CPS Torrent verification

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

The [fast resume benchmark](../cps-bittorrent/benchmarks/fast_resume.nim)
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

The [TCP benchmark](../cps-bittorrent/benchmarks/loopback_transfer.nim)
ran a seeder and downloader on one scheduler worker with the disk pipeline
enabled. Profiling found byte-at-a-time copies of cached uploads. Across
five alternating pairs of 128 MiB transfers, replacing just those two
copies with bulk copies raised median throughput from 227.71 to
344.05 MiB/s. Moving decoded messages into peer events and simplifying
the upload enqueue brought a separate nine-pair comparison from 345.29
to 358.15 MiB/s. All downloads matched byte for byte. These rates vary
with local system load and include neither source generation nor the
independent comparison after completion.

The [uTP benchmark](../cps-bittorrent/benchmarks/utp_backpressure.nim)
sends 8 MiB, pauses the reader for 500 ms and then reads 4 KiB at a time.
The median of three interleaved runs fell from 10,055 ms at `2c3c9ec` to
643 ms, including the pause. The new sender was still waiting at 500 ms
in every run. The old sender had already finished twice. All six copies
matched the source.

With the background write queue, a 1 ms timer had a longest gap of
1.98 ms while committing 16 MiB to one file and 2.09 ms across 256
files in a separate run. This measures scheduler responsiveness.

These are medians of five release runs of [candidate selection](../cps-bittorrent/benchmarks/candidate_index.nim)
and [piece allocation](../cps-bittorrent/benchmarks/piece_allocation.nim).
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

The [peer bitfield benchmark](../cps-bittorrent/benchmarks/verified_bitfield.nim)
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

Use the [application build and test commands](README.md#development) and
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
