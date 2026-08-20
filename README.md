# CPS Torrent

A native macOS BitTorrent client built with `cps-bittorrent` and the CPS
SwiftUI generator. The SwiftUI side owns the presentation; a long-running Nim
bridge owns torrent sessions, peer traffic, storage, discovery, and state
snapshots.

This repository is the application layer. The reusable protocol implementation
lives in [cps-bittorrent](https://github.com/gabearro/cps-bittorrent).

## Features

- Add torrent files and magnet links
- Download, pause, resume, remove, and recheck torrents
- Per-file selection and priority
- Live peer, tracker, piece, transfer-rate, ETA, and ratio views
- TCP and uTP peers
- DHT, PEX, LSD, web seeds, tracker scrape, and hole punching
- Encrypted peer traffic controls
- Global and per-session bandwidth settings
- NAT traversal status
- Drag-and-drop torrent handling and native file picker
- Session persistence under Application Support
- Typed binary Nim/Swift bridge with latency coverage

## Requirements

- macOS with Xcode
- Nim 2.0 or newer
- The runtime must use `--mm:atomicArc`; the repository's `nim.cfg` already
  supplies the required settings

## Install dependencies

```sh
git clone https://github.com/gabearro/cps-torrent-app
cd cps-torrent-app
nimble install -d -y
```

The project can also be installed as a versioned Nimble dependency:

```sh
nimble install https://github.com/gabearro/cps-torrent-app@#v1.0.0
```

## Run the application

```sh
nim c -r "$(nimble path cps_native_gui)/cps/gui/cli.nim" -- \
  run examples/gui/torrent/app.gui --out out
```

This generates the Xcode project, compiles the Nim bridge, builds the native
application, and launches it.

## Debug the torrent runtime without SwiftUI

The standalone bridge runner uses the same event-loop thread, mailbox, and
torrent client behavior as the GUI:

```sh
nim c -r examples/gui/torrent/cli_debug.nim
```

Pass a torrent file to start a specific session:

```sh
nim c -r examples/gui/torrent/cli_debug.nim example.torrent
```

Without an argument it restores the saved GUI session from:

```text
~/Library/Application Support/CpsTorrent/session.json
```

Debug output is written to stdout and `/tmp/torrent_cli_debug.log`.

## Application structure

```text
examples/gui/torrent/
  app.gui                 UI models, state, actions, reducers
  bridge.nim              torrent runtime and state synchronization
  cli_debug.nim           UI-free runtime harness
  components/             sidebar, details, files, peers, trackers, settings
  swift/                  native picker, drop target, rate and piece views
```

The bridge publishes compact field patches to Swift rather than serializing the
complete application state on every poll.

## Development

```sh
nimble test
```

Tests cover binary request/patch round-trips, malformed-frame rejection, and a
dispatch latency harness. Protocol correctness remains in the
`cps-bittorrent` suite.

## License

MIT

