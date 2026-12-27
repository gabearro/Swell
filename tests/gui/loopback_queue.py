#!/usr/bin/env python3
"""Exercise a real 90-second handoff and wake a private torrent through an incoming peer."""
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

from loopback_priorities import BLOCK, PIECE, Workload, payload, prepare, receive, send

PIECES = 128


def exercise(store):
    with tempfile.TemporaryDirectory(prefix="swell-queue-") as home:
        root = Path(home).resolve()
        directory = root / "transfers"
        directory.mkdir()
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        data = prepare(directory, port, False, Workload(groups=2, pieces=PIECES, rate=0))
        rows = data["torrents"]
        # The last row is a complete read-only original. It must not consume
        # any of the four download slots, even on the first verification.
        for entry in rows:
            entry["policy"]["priority"] = "normal"
        rows[5].update(seedSource="file", seedTorrentPath=rows[5].pop("path"))
        original = directory / rows[5]["name"]
        original.write_bytes(b"".join(payload(5, i) for i in range(PIECES)))
        original.chmod(0o444)
        blocklist = root / "loopback-only.txt"
        blocklist.write_text("0.0.0.0-127.0.0.0\n127.0.0.2-255.255.255.255\n"
                             "::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff\n")
        data["settings"].update(maxConcurrent="4", maxPeers="100", incomingPeersEnabled=True,
                                dhtIndexEnabled=False, encryptionMode="prefer_plaintext",
                                network={"bindAddress": "127.0.0.1", "blocklistPath": str(blocklist),
                                         "writeWorkers": 2})
        session = root / "Library/Application Support/CpsTorrent/session.json"
        session.parent.mkdir(parents=True)
        session.write_text(json.dumps(data))
        env = dict(os.environ, HOME=str(root), CFFIXED_USER_HOME=str(root), TMPDIR=str(root) + "/",
                   GUI_BRIDGE_ALLOW_EXTERNAL="0")
        log = root / "runner.log"
        finish = threading.Event()
        wake = threading.Event()
        errors = []
        peers = []
        resumed = []
        started = time.monotonic()

        def feed(index):
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=12) as sock:
                    key = bytes.fromhex(rows[index]["infoHash"])
                    sock.sendall(b"\x13BitTorrent protocol" + bytes(8) + key + b"-CP3900-%012d" % index)
                    assert receive(sock, 68)[28:48] == key
                    send(sock, b"\x05" + b"\xff" * (PIECES // 8))
                    grant = time.monotonic()
                    send(sock, b"\x01")
                    while not finish.is_set():
                        size, = struct.unpack(">I", receive(sock, 4))
                        assert size < 1_000_000
                        frame = receive(sock, size)
                        if not frame or frame[0] != 6:
                            continue
                        piece, start, length = struct.unpack(">III", frame[1:])
                        assert piece < PIECES and start + length <= PIECE and 0 < length <= BLOCK
                        if index == 0:
                            if not resumed:
                                resumed.append(time.monotonic() - grant)
                                # Do not let a fast peer finish the whole download
                                # between GUI observations of the waking client.
                                assert wake.wait(5)
                        elif finish.wait(0.35):
                            return
                        block = payload(index, piece)[start:start + length]
                        send(sock, b"\x07" + struct.pack(">II", piece, start) + block)
            except (OSError, EOFError) as error:
                # The replacement is closed on preemption. The first peer
                # may close once both ends are seeding.
                if index not in (0, 4) and not finish.is_set():
                    errors.append(error)
            except Exception as error:
                errors.append(error)

        def connect(index):
            thread = threading.Thread(target=feed, args=(index,), daemon=True)
            peers.append(thread)
            thread.start()

        def wait_for(phase, timeout):
            deadline = time.monotonic() + timeout
            while time.monotonic() < deadline:
                if errors:
                    raise errors[0]
                if process.poll() is not None:
                    raise RuntimeError("The queue test process exited")
                if ("STORE " + phase) in log.read_text(errors="replace"):
                    print(f"{phase} at {time.monotonic() - started:.2f} s", flush=True)
                    return
                time.sleep(0.05)
            raise TimeoutError(phase)

        with log.open("wb") as stream:
            process = subprocess.Popen([store], env=env, cwd=root, stdout=stream, stderr=subprocess.STDOUT)
            try:
                wait_for("ready", 15)
                for index in (1, 2, 3):
                    connect(index)
                wait_for("yielded", 108)
                assert time.monotonic() - started >= 89
                connect(4)
                wait_for("replacement", 10)
                connect(0)
                wait_for("woke", 14)
                wake.set()
                wait_for("finished", 15)
                assert resumed and resumed[0] >= 2.5, resumed
            except Exception:
                print(log.read_text(errors="replace")[-2400:])
                raise
            finally:
                finish.set()
                wake.set()
                (root / "shutdown").touch()
                try:
                    process.wait(timeout=20)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
                    raise
                for peer in peers:
                    peer.join(timeout=1)
        assert not errors, errors
        assert process.returncode == 0, log.read_text(errors="replace")[-1600:]
        saved = json.loads(session.read_text())
        assert [x["infoHash"] for x in saved["torrents"]] == [x["infoHash"] for x in rows]
        assert all(not x["paused"] for x in saved["torrents"])
        assert saved["settings"]["maxConcurrent"] == "4"
        for index in [0, 5]:
            path = directory / rows[index]["name"]
            if index == 0:
                path = path / rows[index]["name"]
            with path.open("rb") as file:
                for piece in range(PIECES):
                    assert file.read(PIECE) == payload(index, piece)
                assert not file.read(1)
        print(f"PASS: four slots, one seed, standby, verified replacement, wake after "
              f"{resumed[0]:.2f} s, restored order and two verified files")


if __name__ == "__main__":
    exercise(Path(sys.argv[1]).resolve())
