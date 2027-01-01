# Search and connections

[Swell](../README.md) · [User guide](README.md)

## Search for torrents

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

### Availability and saved searches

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

### Other search sources

The other sources are Library, Torrent Folder, saved feeds and HTTPS
Provider. A provider can be an RSS, Atom or Torznab endpoint.
For a remote text search, put `{query}` in the URL where the encoded search
term belongs, such as `https://example.org/search?q={query}`. Without that
placeholder the app filters the returned titles locally. Searches run on
submission. Exact names and info hashes rank first in library results.
Selecting a library match opens that transfer. Choose **Review**
on a new result to confirm its files and destination in the Add sheet.
The app ships without a public search provider.

## Remote control

**Settings → General → Remote control** can serve a [local Web UI and API](../REMOTE_CONTROL.md).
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

### Network settings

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

Changing the listening port, uTP setting or session protocol reconnects
active transfers.
Paused transfers stay paused.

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

### DNS and file limits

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

## Peer and tracker controls

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="screenshots/peers-dark.png">
  <img src="screenshots/peers-light.png" alt="Ten example peers with their clients, connection sources, protocols, transfer rates and progress.">
</picture>

In this example, six peers send Ubuntu data at a combined **16.5 MiB/s**
and two receive a combined **2.5 MiB/s** from Swell. The sidebar shows the
selected torrent’s download speed. The status bar totals all eight transfers
at **27.0 MiB/s down** and **8.0 MiB/s up**. The peer addresses are examples.

### WebTorrent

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

### Manage peers and trackers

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
  score and byte totals. **Requests** shows blocks in both directions.
  Several pieces can be in flight with the same peer. On uncapped TCP
  and WebRTC connections, up to four ready upload blocks can share one
  write and show **Writing** together. With an upload limit or uTP, one
  block shows **Writing** at a time so later blocks can still be cancelled.
  Block response time includes queueing. The socket round trip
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

### Check the router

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

### Automatic port mapping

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

## Hole punching and connection labels

Hole punching uses a mutual peer to arrange simultaneous uTP connections.
Turn on **uTP** and **Hole punching** in **Settings → BitTorrent**. Peer
exchange helps the client find relays. Private torrents disable this path.

In **Peers**, double-click a row or click its information button for the
client's name, negotiated features, listen port and introduction history
when available. The app
prefers the name and version the peer supplies in the extension handshake.
If the peer omits it, the app tries to identify the client from its peer ID.

Swell sends its name and app version (for example, `Swell/1.2.8`) in the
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
