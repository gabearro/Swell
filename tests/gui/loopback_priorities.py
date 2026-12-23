#!/usr/bin/env python3
"""Check both sides of the shared bandwidth limit using three private torrents."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import signal
import socket
import struct
import subprocess
import tempfile
import threading
import time

from loopback_transfer import PIECE, bencode

MIB = 1024 * 1024
BLOCK = 16 * 1024
COUNT = 384
CAP = 2 * MIB
WEIGHTS = {"first": 12, "normal": 4, "background": 1}


def payload(peer, piece):
    return bytes([65 + peer]) * (PIECE - 4) + struct.pack(">I", piece)


def prepare(directory, port, upload):
    settings = dict(downloadDir=str(directory), listenPort=str(port), maxPeers="12",
                    uploadBandwidth="2", uploadBandwidthUnit="MiB", maxConcurrent="0",
                    downloadBandwidth="2", downloadBandwidthUnit="MiB", bandwidthPercent="100",
                    webSeedEnabled=False, dhtEnabled=False, portMappingEnabled=False, lsdEnabled=False,
                    pexEnabled=False, trackerScrapeEnabled=False, utpEnabled=False, holepunchEnabled=False)
    rows = []
    for peer, priority in enumerate(WEIGHTS):
        name = priority + ".bin"
        path = directory / (priority + ".torrent")
        hashes = b"".join(hashlib.sha1(payload(peer, i)).digest() for i in range(COUNT))
        info = {"private": 1, "piece length": PIECE, "name": name, "pieces": hashes, "length": PIECE * COUNT}
        path.write_bytes(bencode({"info": info}))
        entry = dict(name=name, downloadDir=str(directory), paused=False,
                     infoHash=hashlib.sha1(bencode(info)).hexdigest(),
                     policy=dict(position=peer, priority=priority))
        if upload:
            with (directory / name).open("wb") as file:
                for i in range(COUNT):
                    file.write(payload(peer, i))
            (directory / name).chmod(0o444)
            entry.update(seedSource="file", seedTorrentPath=str(path))
        else:
            entry["path"] = str(path)
        rows.append(entry)
    return dict(settings=settings, torrents=rows)


def receive(sock, length):
    data = b""
    while len(data) < length:
        part = sock.recv(length - len(data))
        if not part:
            raise EOFError("Client disconnected")
        data += part
    return data


def send(sock, data):
    sock.sendall(struct.pack(">I", len(data)) + data)


def serve(sock, peer, info_hash, upload, stop, counts, verified):
    prefix = b"\x13BitTorrent protocol" + bytes(8) + info_hash
    sock.sendall(prefix + b"-CP3900-%012d" % peer)
    assert receive(sock, 68)[28:48] == info_hash
    send(sock, b"\x05" + (b"\x00" if upload else b"\xff") * (COUNT // 8))
    send(sock, b"\x02" if upload else b"\x01")
    offset, choked = 0, True
    requested = set()
    while not stop.is_set():
        size, = struct.unpack(">I", receive(sock, 4))
        assert size < 1_000_000
        data = receive(sock, size)
        if not data:
            continue
        if upload:
            if data[0] == 1:
                choked = False
            elif data[0] == 0:
                choked = True
                requested.clear()
            elif data[0] == 7:
                piece, start = struct.unpack(">II", data[1:9])
                assert data[9:] == payload(peer, piece)[start:start + BLOCK]
                requested.discard((piece, start))
                counts[peer] += BLOCK
            while not choked and len(requested) < 16 and offset < PIECE * COUNT:
                piece, start = divmod(offset, PIECE)
                requested.add((piece, start))
                send(sock, b"\x06" + struct.pack(">III", piece, start, BLOCK))
                offset += BLOCK
        elif data[0] == 6:
            piece, start, length = struct.unpack(">III", data[1:])
            assert piece < COUNT and start + length <= PIECE and 0 < length <= BLOCK
            send(sock, b"\x07" + data[1:9] + payload(peer, piece)[start:start + length])
        elif data[0] == 4:
            piece, = struct.unpack(">I", data[1:])
            assert piece < COUNT
            verified[peer].add(piece)
            counts[peer] = len(verified[peer]) * PIECE


def measure(port, rows, upload):
    stop = threading.Event()
    verified = [set() for _ in rows]
    counts = [0 for _ in rows]
    errors = []

    def peer_task(index):
        try:
            with socket.socket() as sock:
                sock.settimeout(8)
                sock.connect(("127.0.0.1", port))
                serve(sock, index, bytes.fromhex(rows[index]["infoHash"]), upload, stop, counts, verified)
        except Exception as error:
            if not stop.is_set():
                errors.append(error)

    peers = [threading.Thread(target=peer_task, args=(i,)) for i in range(len(rows))]
    for thread in peers:
        thread.start()
    start = None
    deadline = time.monotonic() + 40
    try:
        while time.monotonic() < deadline:
            if errors:
                raise errors[0]
            current, tick = counts.copy(), time.monotonic()
            if start is None and min(current) >= 2 * PIECE and sum(current) >= 3 * CAP:
                base, start = current, tick
            if start is not None and tick - start >= 8:
                break
            time.sleep(0.05)
        else:
            raise TimeoutError(f"Peer warmup stalled at {counts}")
    finally:
        stop.set()
        for thread in peers:
            thread.join()
    amounts = [after - before for before, after in zip(base, current)]
    shares = [value / sum(amounts) for value in amounts]
    rate = sum(amounts) / (tick - start) / MIB
    print("Upload" if upload else "Verified download", [round(x * 100, 2) for x in shares],
          "at", round(rate, 3), "MiB/s", flush=True)
    # This is an optional live timing test. Allow for one-piece quantization,
    # transport overhead, kernel buffering and callback scheduling.
    assert 1.65 <= rate <= 2.2, rate
    for share, weight in zip(shares, WEIGHTS.values()):
        assert abs(share - weight / sum(WEIGHTS.values())) < 0.05, shares
    return verified


def verify(directory, rows, upload, verified):
    for index, row in enumerate(rows):
        path = directory / row["name"]
        if not upload:
            path = path / row["name"]
        with path.open("rb") as file:
            pieces = range(COUNT) if upload else verified[index]
            assert pieces
            for piece in pieces:
                file.seek(PIECE * piece)
                assert file.read(PIECE) == payload(index, piece)


def run(cli, upload):
    with tempfile.TemporaryDirectory(prefix="cps-limits-") as home:
        root = Path(home)
        directory = root / "transfers"
        directory.mkdir()
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        data = prepare(directory, port, upload)
        session = root / "Library/Application Support/CpsTorrent/session.json"
        session.parent.mkdir(parents=True)
        session.write_text(json.dumps(data))
        original = session.read_bytes()
        with (root / "runner.log").open("w+") as log:
            env = dict(os.environ, HOME=home, CPS_TORRENT_CLI_LOG=str(root / "fixture.log"))
            process = subprocess.Popen([cli, "--session"], env=env,
                                       stdout=log, stderr=subprocess.STDOUT)
            try:
                # The listener can be available before all three clients
                # have checked their data. Wait for actual startup events.
                deadline = time.monotonic() + 15
                while True:
                    if process.poll() is not None:
                        raise RuntimeError("The test runner stopped during startup.")
                    events = (root / "runner.log").read_bytes()
                    if events.count(b"[UI] Started torrent ") >= len(data["torrents"]):
                        break
                    if time.monotonic() >= deadline:
                        raise TimeoutError("The test transfers did not start in time.")
                    time.sleep(0.05)
                verified = measure(port, data["torrents"], upload)
            except Exception:
                log.seek(0)
                print(log.read()[-1500:])
                raise
            finally:
                if process.poll() is None:
                    process.send_signal(signal.SIGINT)
                try:
                    process.wait(timeout=20)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
                    raise
        assert process.returncode == 0
        assert session.read_bytes() == original
        verify(directory, data["torrents"], upload, verified)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", type=Path, required=True, help="Release build of cli_debug")
    args = parser.parse_args()
    for direction in (False, True):
        run(args.cli.resolve(), direction)
    print("PASS: weighted shared cap, verified downloads, read-only uploads and session isolation")
