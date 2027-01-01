#!/usr/bin/env python3
"""Exercise the CLI or generated Swift store with weighted private transfers."""

import argparse
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import queue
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
WEIGHTS = {"first": 12, "normal": 4, "background": 1}


@dataclass(frozen=True)
class Workload:
    groups: int = 1
    pieces: int = 384
    rate: int = 2
    percent: int = 100
    seconds: int = 8

    @property
    def cap(self):
        return self.rate * MIB * self.percent // 100


CLI = Workload()
STORE = Workload(groups=5, pieces=1536, rate=30, percent=80, seconds=18)


def payload(peer, piece):
    return bytes([65 + peer]) * (PIECE - 4) + struct.pack(">I", piece)


def prepare(directory, port, upload, workload, *, count=None):
    settings = dict(downloadDir=str(directory), listenPort=str(port), maxPeers="12",
                    uploadBandwidth="2", uploadBandwidthUnit="MiB", maxConcurrent="0",
                    downloadBandwidth=str(workload.rate), downloadBandwidthUnit="MiB",
                    bandwidthPercent=str(workload.percent),
                    webSeedEnabled=False, dhtEnabled=False, portMappingEnabled=False, lsdEnabled=False,
                    pexEnabled=False, trackerScrapeEnabled=False, utpEnabled=False, holepunchEnabled=False)
    rows = []
    for peer, priority in enumerate((list(WEIGHTS) * workload.groups)[:count]):
        stem = f"{priority}-{peer}"
        name = stem + ".bin"
        path = directory / (stem + ".torrent")
        hashes = b"".join(hashlib.sha1(payload(peer, i)).digest() for i in range(workload.pieces))
        info = {"private": 1, "piece length": PIECE, "name": name, "pieces": hashes,
                "length": PIECE * workload.pieces}
        path.write_bytes(bencode({"info": info}))
        entry = dict(name=name, downloadDir=str(directory), paused=False,
                     infoHash=hashlib.sha1(bencode(info)).hexdigest(),
                     policy=dict(position=peer, priority=priority))
        if upload:
            with (directory / name).open("wb") as file:
                for i in range(workload.pieces):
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


def serve(sock, peer, info_hash, upload, stop, counts, verified, replies, requested_bytes, pieces):
    prefix = b"\x13BitTorrent protocol" + bytes(8) + info_hash
    sock.sendall(prefix + b"-CP3900-%012d" % peer)
    assert receive(sock, 68)[28:48] == info_hash
    assert pieces % 8 == 0
    send(sock, b"\x05" + (b"\x00" if upload else b"\xff") * (pieces // 8))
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
            while not choked and len(requested) < 16 and offset < PIECE * pieces:
                piece, start = divmod(offset, PIECE)
                requested.add((piece, start))
                send(sock, b"\x06" + struct.pack(">III", piece, start, BLOCK))
                offset += BLOCK
        elif data[0] == 6:
            piece, start, length = struct.unpack(">III", data[1:])
            assert piece < pieces and start + length <= PIECE and 0 < length <= BLOCK
            if (piece, start) not in requested:
                requested.add((piece, start))
                requested_bytes[peer] += length
            replies.put((piece, start, length))
        elif data[0] == 4:
            piece, = struct.unpack(">I", data[1:])
            assert piece < pieces
            verified[peer].add(piece)
            counts[peer] = len(verified[peer]) * PIECE


def measure(port, rows, upload, workload):
    stop = threading.Event()
    verified = [set() for _ in rows]
    counts = [0 for _ in rows]
    requested_bytes = [0 for _ in rows]
    peak_backlog = [0 for _ in rows]
    errors = []

    def write_blocks(sock, index, replies):
        # A rate-limited downloader can pipeline enough requests to fill the
        # seed's TCP send buffer. Keep reading HAVE while sendall is blocked
        # so the measurement still follows the client's verified pieces.
        try:
            while not stop.is_set():
                request = replies.get()
                if request is None:
                    return
                piece, start, length = request
                block = payload(index, piece)[start:start + length]
                send(sock, b"\x07" + struct.pack(">II", piece, start) + block)
        except Exception as error:
            if not stop.is_set():
                errors.append(error)

    def peer_task(index):
        try:
            with socket.socket() as sock:
                sock.settimeout(8)
                sock.connect(("127.0.0.1", port))
                replies = writer = None
                if not upload:
                    replies = queue.SimpleQueue()
                    writer = threading.Thread(target=write_blocks, args=(sock, index, replies))
                    writer.start()
                try:
                    serve(sock, index, bytes.fromhex(rows[index]["infoHash"]), upload, stop,
                          counts, verified, replies, requested_bytes, workload.pieces)
                finally:
                    if writer is not None:
                        # Wake either an idle writer or a blocked send before closing.
                        replies.put(None)
                        try:
                            sock.shutdown(socket.SHUT_WR)
                        except OSError:
                            pass
                        writer.join()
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
            if start is None and min(current) >= 2 * PIECE and sum(current) >= 3 * workload.cap:
                base, start = current, tick
            if start is not None and not upload:
                for i, done in enumerate(current):
                    peak_backlog[i] = max(peak_backlog[i], requested_bytes[i] - done)
            if start is not None and tick - start >= workload.seconds:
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
    weights = [WEIGHTS[row["policy"]["priority"]] for row in rows]
    if workload == STORE:
        assert 0.95 <= rate * MIB / workload.cap <= 1.025, rate
    else:
        assert 1.65 <= rate <= 2.2, rate
    for share, weight in zip(shares, weights):
        assert share > 0 and abs(share - weight / sum(weights)) < 0.05 / workload.groups, shares
    if not upload:
        # REQUEST minus HAVE counts even partial pieces, pending hashes and
        # socket buffers. Under contention, a fast seed used to queue over
        # 17 seconds of work on the background lane. Allow ample headroom
        # above the scheduler's 1.5 to 2.5 second target for this upper bound.
        seconds = [amount * sum(weights) / (workload.cap * weight)
                   for amount, weight in zip(peak_backlog, weights)]
        print("Peak unverified request backlog (seconds)", [round(x, 2) for x in seconds])
        assert max(seconds) <= 6, seconds
    return verified


def verify(directory, rows, upload, verified, workload):
    for index, row in enumerate(rows):
        path = directory / row["name"]
        if not upload:
            path = path / row["name"]
        with path.open("rb") as file:
            pieces = range(workload.pieces) if upload else verified[index]
            assert pieces
            for piece in pieces:
                file.seek(PIECE * piece)
                assert file.read(PIECE) == payload(index, piece)


def run(executable, upload, workload):
    gui = workload == STORE
    assert not (gui and upload)
    with tempfile.TemporaryDirectory(prefix="cps-limits-") as home:
        root = Path(home).resolve()
        directory = root / "transfers"
        directory.mkdir()
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        data = prepare(directory, port, upload, workload)
        if gui:
            blocklist = root / "loopback-only.txt"
            blocklist.write_text("0.0.0.0-127.0.0.0\n127.0.0.2-255.255.255.255\n"
                                 "::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff\n")
            data["settings"].update(maxPeers="400", uploadBandwidth="20", incomingPeersEnabled=True,
                                    encryptionMode="prefer_plaintext", dhtIndexEnabled=False,
                                    network={"bindAddress": "127.0.0.1", "blocklistPath": str(blocklist)})
        session = root / "Library/Application Support/CpsTorrent/session.json"
        session.parent.mkdir(parents=True)
        session.write_text(json.dumps(data))
        original = session.read_bytes()
        with (root / "runner.log").open("w+") as log:
            env = dict(os.environ, HOME=str(root), CFFIXED_USER_HOME=str(root), TMPDIR=str(root),
                       CPS_TORRENT_CLI_LOG=str(root / "fixture.log"))
            command = [executable, str(len(data["torrents"])) if gui else "--session"]
            process = subprocess.Popen(command, env=env, cwd=root,
                                       stdout=log, stderr=subprocess.STDOUT)
            try:
                # The listener can be available before all clients
                # have checked their data. Wait for actual startup events.
                deadline = time.monotonic() + (35 if gui else 15)
                while True:
                    if process.poll() is not None:
                        raise RuntimeError("The test runner stopped during startup.")
                    events = (root / "runner.log").read_bytes()
                    if (b"STORE READY" in events if gui else
                            events.count(b"[UI] Started torrent ") >= len(data["torrents"])):
                        break
                    if time.monotonic() >= deadline:
                        raise TimeoutError("The test transfers did not start in time.")
                    time.sleep(0.05)
                verified = measure(port, data["torrents"], upload, workload)
            except Exception:
                log.seek(0)
                print(log.read()[-1500:])
                raise
            finally:
                if gui:
                    (root / "shutdown").touch()
                elif process.poll() is None:
                    process.send_signal(signal.SIGINT)
                try:
                    process.wait(timeout=20)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
                    raise
        if gui:
            events = (root / "runner.log").read_text(errors="replace")
            for line in events.splitlines():
                if "STORE RESULT" in line:
                    print(line[line.index("STORE RESULT"):])
            assert process.returncode == 0, events[-1500:]
            saved = json.loads(session.read_text())["torrents"]
            assert sorted(x["infoHash"] for x in saved) == sorted(x["infoHash"] for x in data["torrents"])
        else:
            assert process.returncode == 0
            assert session.read_bytes() == original
        verify(directory, data["torrents"], upload, verified, workload)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument("--cli", type=Path, help="Release build of cli_debug")
    target.add_argument("--store", type=Path, help="Swift runner built by run_swift_tests.sh")
    args = parser.parse_args()
    if args.store:
        run(args.store.resolve(), False, STORE)
        print("PASS: concurrent Swift downloads, weighted shares, verified files and clean shutdown")
    else:
        for direction in (False, True):
            run(args.cli.resolve(), direction, CLI)
        print("PASS: weighted shared cap, verified downloads, read-only uploads and session isolation")
