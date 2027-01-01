#!/usr/bin/env python3
"""Measure the generated Swell window under controlled, verified upload demand."""

import argparse
import concurrent.futures
import json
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


def receiver(index, port, row, active, interval, stop):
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
                    assert message[9:] == payload(index, piece)[offset:offset + BLOCK]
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


def run(args, root):
    transfers = root / "transfers"
    transfers.mkdir()
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    data = prepare(transfers, port, True, Workload(groups=9, pieces=PIECES))
    data["torrents"] = data["torrents"][:SEEDS]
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
    with (root / "runner.log").open("w+") as log, concurrent.futures.ThreadPoolExecutor(SEEDS) as pool:
        process = subprocess.Popen([args.store, str(SEEDS), str(args.seconds)], cwd=root, env=env,
                                   stdout=log, stderr=subprocess.STDOUT)
        stop = threading.Event()
        try:
            deadline = time.monotonic() + 70
            while not (root / "ready").exists():
                if process.poll() is not None or time.monotonic() > deadline:
                    raise RuntimeError("The seeding window did not finish starting")
                time.sleep(0.05)
            peers = [pool.submit(receiver, i, port, row, i < args.receivers, args.gap_ms / 1000, stop)
                     for i, row in enumerate(data["torrents"])]
            if process.wait(timeout=args.seconds + 50) != 0:
                raise RuntimeError("The seeding probe failed")
            stop.set()
            arrivals = [t for peer in peers for t in peer.result()]
            log.seek(0)
            print(next(line.strip() for line in log if line.startswith("Seeds ")))
            # Measure payload arrival separately from the last UI snapshot.
            # Exclude warmup and the final second around teardown.
            duration = args.seconds - 1
            start = min(arrivals, default=0) + 3
            measured = sum(start <= t < start + duration for t in arrivals)
            print(f"{args.receivers} receivers · {len(arrivals)} verified blocks including warmup · "
                  f"{measured * BLOCK / 1024 / duration:.1f} KiB/s received")
        except Exception:
            log.seek(0)
            print(log.read()[-1500:])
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
    parser.add_argument("--receivers", type=int, default=SEEDS)
    parser.add_argument("--gap-ms", type=int, default=900)
    options = parser.parse_args()
    if not (10 <= options.seconds <= 120 and 0 <= options.receivers <= SEEDS and 1 <= options.gap_ms <= 5000):
        parser.error("Use 10–120 seconds, 0–26 receivers and 1–5000 ms per block")
    options.store = options.store.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="swell-seeds-") as home:
        run(options, Path(home).resolve())
