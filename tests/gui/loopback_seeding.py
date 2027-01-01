#!/usr/bin/env python3
"""Measure the generated Swell window with paced uploads or a private download."""

import argparse
import concurrent.futures
import json
import math
import os
from pathlib import Path
import socket
import struct
import subprocess
import tempfile
import threading
import time

from loopback_priorities import BLOCK, PIECE, Workload, payload, prepare, receive, send

SEEDS = 26
PIECES = 56
MIXED_PEERS = 22
MIXED_UP_KIB = 7475
MIXED_DOWN_KIB = 2
TABS = ("overview", "files", "peers", "trackers", "pieces")


def receiver(index, port, row, active, interval, stop, source=None):
    received = []
    with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
        try:
            info_hash = bytes.fromhex(row["infoHash"])
            send_id = b"-SE0100-%012d" % index
            sock.sendall(b"\x13BitTorrent protocol" + bytes(8) + info_hash + send_id)
            handshake = receive(sock, 68)
            assert handshake[28:48] == info_hash
            send(sock, b"\x05" + bytes(PIECES // 8))
            if not active:
                stop.wait()
                return received
            send(sock, b"\x02")
            start = None
            while not stop.is_set():
                size, = struct.unpack(">I", receive(sock, 4))
                assert size <= BLOCK + 9
                message = receive(sock, size)
                if message[:1] == b"\x01":
                    start = time.monotonic() - len(received) * interval
                elif message[:1] == b"\x00":
                    start = None
                    continue
                elif message[:1] == b"\x07":
                    assert start is not None
                    assert message[1:9] == struct.pack(">II", piece, offset)
                    assert message[9:] == payload(index if source is None else source, piece)[offset:offset + BLOCK]
                    received.append(time.monotonic())
                    if stop.wait(max(0, start + len(received) * interval - time.monotonic())):
                        break
                else:
                    continue
                piece, offset = divmod(len(received) * BLOCK, PIECE)
                piece %= PIECES
                send(sock, b"\x06" + struct.pack(">III", piece, offset, BLOCK))
        except (EOFError, ConnectionError):
            # The probe shuts down the bridge before exiting. It checks that
            # all connections are still live at the end of the measurement.
            pass
    assert received, f"Peer {index} received no payload"
    return received


def sender(port, row, pieces, rate, stop):
    reported, sent = set(), []
    with socket.create_connection(("127.0.0.1", port), timeout=10) as sock:
        try:
            info_hash = bytes.fromhex(row["infoHash"])
            sock.sendall(b"\x13BitTorrent protocol" + bytes(8) + info_hash + b"-SE0100-000000000001")
            assert receive(sock, 68)[28:48] == info_hash
            send(sock, b"\x05" + b"\xff" * (pieces // 8))
            send(sock, b"\x01")
            while not stop.is_set():
                size, = struct.unpack(">I", receive(sock, 4))
                assert size <= BLOCK + 9
                data = receive(sock, size)
                if data[:1] == b"\x04":
                    piece, = struct.unpack(">I", data[1:])
                    assert piece < pieces
                    reported.add(piece)
                if data[:1] != b"\x06":
                    continue
                piece, offset, length = struct.unpack(">III", data[1:])
                assert piece < pieces and offset + length <= PIECE and length == BLOCK
                if not sent:
                    start = time.monotonic()
                due = start + (len(sent) + 1) * BLOCK / (rate * 1024)
                if due > time.monotonic() and stop.wait(max(0, due - time.monotonic())):
                    break
                send(sock, b"\x07" + data[1:9] + payload(0, piece)[offset:offset + length])
                sent.append(time.monotonic())
        except (EOFError, ConnectionError):
            pass
    # At 2 KiB/s one block takes eight seconds. A short mixed run can
    # exercise the downloader without finishing a complete 64 KiB piece.
    assert sent and (reported or rate == MIXED_DOWN_KIB), "No download progress"
    # Check every HAVE on disk after shutdown, outside the measurement.
    with (Path(row["downloadDir"]) / row["name"] / row["name"]).open("rb") as file:
        for piece in sorted(reported):
            file.seek(piece * PIECE)
            assert file.read(PIECE) == payload(0, piece)
    print(f"{len(reported)} announced pieces matched the source on disk")
    return sent


def run(args, root):
    transfers = root / "transfers"
    transfers.mkdir()
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    mixed = args.mixed_receivers is not None
    download = args.download_kib is not None or mixed
    count = 2 if mixed else 1 if download else SEEDS
    if mixed:
        pieces = 16000
        workload = Workload(groups=1, pieces=pieces, rate=32)
    elif download:
        # A whole-byte bitfield and enough headroom to avoid entering seeding.
        pieces = max(96, math.ceil(args.download_kib * 1024 * (args.seconds + 20) / (8 * PIECE)) * 8)
        workload = Workload(groups=1, pieces=pieces, rate=32)
    else:
        workload = Workload(groups=9, pieces=PIECES)
    data = prepare(transfers, port, not download, workload, count=1 if mixed else count)
    if mixed:
        # A sparse, 10%-complete selection alongside one busy seed. Use
        # distinct source directories and the real full-file verification.
        slow = data["torrents"][0]
        partial = transfers / slow["name"] / slow["name"]
        partial.parent.mkdir()
        with partial.open("wb") as file:
            file.truncate(PIECE * pieces)
            for piece in range(0, pieces, 10):
                file.seek(piece * PIECE)
                file.write(payload(0, piece))
        uploads = root / "uploads"
        uploads.mkdir()
        seed = prepare(uploads, port, True, Workload(pieces=PIECES), count=2)["torrents"][1]
        data["torrents"] = [slow, seed]
        data["settings"].update(maxPeers="48", uploadBandwidth="12")
    for row in data["torrents"]:
        row["paused"] = True
    blocklist = root / "loopback-only.txt"
    blocklist.write_text("0.0.0.0-127.0.0.0\n127.0.0.2-255.255.255.255\n"
                         "::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff\n")
    data["settings"].update(incomingPeersEnabled=True, dhtIndexEnabled=False, webTorrentEnabled=False,
                            network={"bindAddress": "127.0.0.1", "blocklistPath": str(blocklist)})
    session = root / "Library/Application Support/CpsTorrent/session.json"
    session.parent.mkdir(parents=True)
    session.write_text(json.dumps(data))
    env = dict(os.environ, HOME=str(root), CFFIXED_USER_HOME=str(root), TMPDIR=str(root))
    workers = MIXED_PEERS + 1 if mixed else count
    env["SWELL_TEST_SEED_PEERS"] = str(MIXED_PEERS if mixed else 0)
    with (root / "runner.log").open("w+") as log, concurrent.futures.ThreadPoolExecutor(workers) as pool:
        process = subprocess.Popen([args.store, str(count), str(args.seconds), str(TABS.index(args.tab)),
                                    str(download).lower(), str(args.covered).lower()], cwd=root, env=env,
                                   stdout=log, stderr=subprocess.STDOUT)
        stop = threading.Event()
        incoming, peers = None, []
        try:
            deadline = time.monotonic() + 70
            while not (root / "ready").exists():
                if process.poll() is not None or time.monotonic() > deadline:
                    raise RuntimeError("The seeding window did not finish starting")
                time.sleep(0.05)
            if mixed:
                slow, seed = data["torrents"]
                incoming = pool.submit(sender, port, slow, pieces, MIXED_DOWN_KIB, stop)
                interval = BLOCK * args.mixed_receivers / (MIXED_UP_KIB * 1024)
                for i in range(MIXED_PEERS):
                    peers.append(pool.submit(receiver, i, port, seed, i < args.mixed_receivers, interval, stop, 1))
                    time.sleep(0.012)
            elif download:
                peers = [pool.submit(sender, port, data["torrents"][0], pieces, args.download_kib, stop)]
            else:
                peers = [pool.submit(receiver, i, port, row, i < args.receivers, args.gap_ms / 1000, stop)
                         for i, row in enumerate(data["torrents"])]
            if process.wait(timeout=args.seconds + 50) != 0:
                raise RuntimeError("The seeding probe failed")
            stop.set()
            arrivals = [t for peer in peers for t in peer.result()]
            log.seek(0)
            for line in log:
                if line.startswith(("Seeds ", "Downloads ", "Mixed ", "Work ")):
                    print(line.strip())
            # Measure payload arrival separately from the last UI snapshot.
            # Exclude warmup and the final second around teardown.
            duration = args.seconds - 1
            start = min(arrivals, default=0) + 3
            measured = sum(start <= t < start + duration for t in arrivals)
            who = "1 sender" if download else f"{args.receivers} receivers"
            if mixed:
                print(f"{len(incoming.result())} slow download blocks including warmup")
                who = f"{args.mixed_receivers} requesting of {MIXED_PEERS} connected"
            print(f"{who} · {len(arrivals)} blocks including warmup · "
                  f"{measured * BLOCK / 1024 / duration:.1f} KiB/s on loopback")
        except Exception:
            log.seek(0)
            print(log.read()[-1500:])
            # A peer can fail before Swift's connection deadline. Surface
            # the original failure instead of reporting only the timeout.
            for index, peer in enumerate([incoming, *peers]):
                if peer is not None and peer.done() and not peer.cancelled():
                    error = peer.exception()
                    if error is not None:
                        print(f"Loopback worker {index} failed: {error!r}")
            raise
        finally:
            stop.set()
            if process.poll() is None:
                process.kill()
                process.wait()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("store", type=Path)
    parser.add_argument("--seconds", type=int, default=30)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--receivers", type=int, default=SEEDS)
    mode.add_argument("--download-kib", type=int, help="Download one private torrent at this many KiB/s")
    mode.add_argument("--mixed-receivers", type=int, choices=range(1, MIXED_PEERS + 1),
                      help="Request a combined 7.3 MiB/s from one seed alongside a 2 KiB/s download")
    parser.add_argument("--tab", choices=TABS, default="overview")
    parser.add_argument("--covered", action="store_true", help="Order out the library and verify catch-up on reveal")
    parser.add_argument("--gap-ms", type=int, default=900)
    options = parser.parse_args()
    if not (10 <= options.seconds <= 120 and 0 <= options.receivers <= SEEDS and 1 <= options.gap_ms <= 5000):
        parser.error("Use 10–120 seconds, 0–26 receivers and 1–5000 ms per block")
    if options.download_kib is not None and not (
            16 <= options.download_kib <= 16384 and (options.seconds + 20) * options.download_kib <= 1024**2):
        parser.error("Use 16–16384 KiB/s and keep the download including 20 seconds of headroom under 1 GiB")
    options.store = options.store.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="swell-seeds-") as home:
        run(options, Path(home).resolve())
