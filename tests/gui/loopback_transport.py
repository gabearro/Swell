#!/usr/bin/env python3
"""Time a private libtorrent 2.x seed against the release bridge and Swift store.

Run tests/gui/run_swift_tests.sh --transport-store /path/to/CpsTorrent.app
with PYTHON pointing to a Python 3 interpreter with libtorrent bindings.
Add --uncapped --size-mib 256 --repeat 3 for three larger TCP and uTP runs.
"""

import argparse
import filecmp
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time

import libtorrent as lt

from loopback_holepunch import BLOCKED, HOST, choose_port, seeding, wait_for_event


NAME = "loop-test.bin"
PIECE = 256 * 1024
MIB = 1024 * 1024


def prepare(home, size_mib, port, transport, uncapped):
    source = home / "seed"
    downloads = home / "downloads"
    session = home / "Library/Application Support/CpsTorrent/session.json"
    for folder in (source, downloads, session.parent):
        folder.mkdir(parents=True)

    # Keep the fixture reproducible and allocate only one piece at a time.
    hashes = bytearray()
    with (source / NAME).open("wb") as file:
        for index in range(size_mib * MIB // PIECE):
            data = hashlib.shake_256(index.to_bytes(4, "big")).digest(PIECE)
            file.write(data)
            hashes.extend(hashlib.sha1(data).digest())
    info = {b"name": NAME.encode(), b"piece length": PIECE, b"length": size_mib * MIB,
            b"pieces": bytes(hashes), b"private": 1}
    torrent = home / "test.torrent"
    torrent.write_bytes(lt.bencode({b"info": info}))
    blocklist = home / "loopback-only.txt"
    blocklist.write_text("".join(f"{start}-{end}\n" for start, end in BLOCKED[HOST]))
    settings = {
        "network": {"bindAddress": HOST, "blocklistPath": str(blocklist)},
        "listenPort": str(port), "downloadDir": str(downloads), "maxPeers": "8",
        "incomingPeersEnabled": True, "encryptionMode": "prefer_plaintext",
        "utpEnabled": transport == "uTP", "holepunchEnabled": False,
        "dhtEnabled": False, "dhtIndexEnabled": False, "lsdEnabled": False,
        "pexEnabled": False, "portMappingEnabled": False, "webSeedEnabled": False,
        "trackerScrapeEnabled": False, "pauseAfterDownload": False,
        # Exercise the normal 80% preset with 24 MiB/s down and 16 MiB/s up.
        "bandwidthPercent": "80", "downloadBandwidthUnit": "MiB", "uploadBandwidthUnit": "MiB",
        "downloadBandwidth": "0" if uncapped else "30", "uploadBandwidth": "0" if uncapped else "20",
    }
    entry = {"name": NAME, "path": str(torrent), "downloadDir": str(downloads),
             "paused": False, "infoHash": hashlib.sha1(lt.bencode(info)).hexdigest()}
    session.write_text(json.dumps({"settings": settings, "torrents": [entry]}))
    return torrent


def download(store, home, port, seed, transport):
    output = home / "store.log"
    env = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home), TMPDIR=str(home))
    with output.open("xb") as log:
        process = subprocess.Popen([store], cwd=home, env=env, stdout=log,
                                   stderr=subprocess.STDOUT, start_new_session=True)
        try:
            wait_for_event(process, output, b"STORE READY", 20)
            start = time.monotonic()
            seed.connect_peer((HOST, port))
            wait_for_event(process, output, b"STORE TRANSPORT ", 15, interval=0.01)
            wait_for_event(process, output, b"STORE VERIFIED", 90, interval=0.01)
            elapsed = time.monotonic() - start
        except Exception:
            print(output.read_text(errors="replace")[-2000:])
            raise
        finally:
            (home / "shutdown").touch()
            try:
                process.wait(timeout=20)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
                raise
    events = output.read_text(errors="replace")
    seen = {line.split()[-1] for line in events.splitlines() if line.startswith("STORE TRANSPORT ")}
    if process.returncode or seen != {transport}:
        raise AssertionError(f"Expected clean shutdown and only {transport} peers\n{events[-2000:]}")
    return elapsed


def run(store, transport, size_mib, uncapped):
    with tempfile.TemporaryDirectory(prefix="cps-transport-") as directory:
        home = Path(directory).resolve()
        port = choose_port()
        torrent = prepare(home, size_mib, port, transport, uncapped)
        with seeding(torrent, tcp=transport == "TCP", upload_limit=0) as (_, seed):
            elapsed = download(store, home, port, seed, transport)
        if not filecmp.cmp(home / "seed" / NAME, home / "downloads" / NAME / NAME, shallow=False):
            raise AssertionError(f"{transport} download differs from the seed")
        print(f"PASS: {transport} {size_mib} MiB in {elapsed:.3f} s, {size_mib / elapsed:.2f} MiB/s "
              "from dial to GUI completion, verified byte for byte", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--store", required=True, type=Path, help="Generated Swift transport runner")
    parser.add_argument("--uncapped", action="store_true", help="Remove both GUI bandwidth caps")
    parser.add_argument("--size-mib", type=int, default=128, help="Size per transfer, 8–512 MiB")
    parser.add_argument("--repeat", type=int, default=1, help="Number of TCP and uTP pairs")
    args = parser.parse_args()
    if not 8 <= args.size_mib <= 512 or args.repeat < 1:
        parser.error("Use --size-mib 8–512 and a positive --repeat")
    if not args.store.is_file() or not Path(os.environ.get("GUI_BRIDGE_DYLIB", "")).is_file():
        parser.error("Use run_swift_tests.sh --transport-store APP to supply the runner and bridge")
    cap = "uncapped" if args.uncapped else "24 MiB/s download cap"
    for trial in range(1, args.repeat + 1):
        print(f"libtorrent {lt.__version__}, {cap}, pair {trial}/{args.repeat}", flush=True)
        for mode in ("TCP", "uTP"):
            run(args.store.resolve(), mode, args.size_mib, args.uncapped)
