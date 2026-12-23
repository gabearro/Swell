#!/usr/bin/env python3
"""Exercise a real build against private, reproducible torrents on loopback."""

import argparse
import hashlib
import json
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import re
import socket
import subprocess
import tempfile
import threading
import time
from urllib.parse import unquote, urlsplit


PIECE = 64 * 1024
APP = Path(__file__).resolve().parents[2] / "out/CpsTorrent.app/Contents/MacOS/CpsTorrent"
CASES = [
    ("Coastal field recordings", "small", [65_671, 69_013, 310_713]),
    ("Orchard archive", "big", [6_000_021, 4_100_143, 3_500_289]),
    ("Long names and metadata – test folder", "many", list(range(1000, 1040))),
]


def bencode(value):
    if isinstance(value, dict):
        return b"d" + b"".join(bencode(k) + bencode(value[k]) for k in sorted(value)) + b"e"
    if isinstance(value, list):
        return b"l" + b"".join(map(bencode, value)) + b"e"
    if isinstance(value, int):
        return b"i%d" % value + b"e"
    if isinstance(value, str):
        value = value.encode()
    return b"%d:" % len(value) + value


class Fixture(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_):
        pass

    def do_GET(self):
        path = unquote(urlsplit(self.path).path)
        if path == "/announce":
            body = bencode(dict(interval=600, peers=b"", complete=1, incomplete=0))
            self.send_response(200)
        else:
            data = self.server.payloads.get(path)
            if data is None:
                return self.send_error(404)
            match = re.fullmatch(r"bytes=(\d+)-(\d+)", self.headers.get("Range", ""))
            if not match:
                return self.send_error(416)
            start, end = map(int, match.groups())
            if not 0 <= start <= end < len(data):
                return self.send_error(416)
            time.sleep(0.06 if path.startswith("/big/") else 0.005)
            body = data[start:end + 1]
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{end}/{len(data)}")
            self.server.ranges.append(len(body))
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def write_session(server, home, dest):
    url = f"http://127.0.0.1:{server.server_port}/"
    torrents = []
    for name, prefix, lengths in CASES:
        files = []
        data = bytearray()
        for i, size in enumerate(lengths, 1):
            filename = f"Sample {i}.bin"
            block = hashlib.sha256((prefix + filename).encode()).digest()
            payload = (block * (size // len(block) + 1))[:size]
            # The multi-file web seed appends the torrent's root directory.
            server.payloads[f"/{prefix}/{name}/{filename}"] = payload
            data.extend(payload)
            files.append(dict(length=size, path=[filename]))
        hashes = b"".join(hashlib.sha1(data[i:i + PIECE]).digest() for i in range(0, len(data), PIECE))
        info = {"private": 1, "piece length": PIECE, "name": name, "pieces": hashes, "files": files}
        torrent = home / f"{prefix}.torrent"
        torrent.write_bytes(bencode({"announce": url + "announce", "url-list": [url + prefix + "/"], "info": info}))
        row = dict(name=name, path=str(torrent), downloadDir=str(dest), paused=False)
        if prefix == "big":
            row["filePriorities"] = ["skip", "skip", "normal"]
        torrents.append(row)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    settings = dict(downloadDir=str(dest), listenPort=str(port), downloadBandwidth="2",
                    downloadBandwidthUnit="MiB", bandwidthPercent="100", pauseAfterDownload=True,
                    webSeedEnabled=True, dhtEnabled=False, portMappingEnabled=False, lsdEnabled=False,
                    pexEnabled=False, trackerScrapeEnabled=False, utpEnabled=False, holepunchEnabled=False)
    path = home / "Library/Application Support/CpsTorrent/session.json"
    path.parent.mkdir(parents=True)
    path.write_text(json.dumps(dict(settings=settings, torrents=torrents)))
    return path


def verify(server, dest, session, gui):
    rows = {r["name"]: r for r in json.loads(session.read_text())["torrents"]}
    total = 0
    for name, prefix, lengths in CASES:
        root = dest / name
        expected = sum(lengths)
        if prefix == "big":
            # The last file begins partway through piece 154.
            shared = sum(lengths[:2]) % PIECE
            expected = shared + lengths[2]
            parts = list(root.glob(".cps-parts-*/154-1.part"))
            if len(parts) != 1 or parts[0].read_bytes() != server.payloads[f"/big/{name}/Sample 2.bin"][-shared:]:
                raise AssertionError("Skipped boundary bytes were lost or expanded")
        for i in range(1, len(lengths) + 1):
            f = root / f"Sample {i}.bin"
            if prefix == "big" and i < 3:
                if f.exists():
                    raise AssertionError(f"Created skipped file {f}")
            elif f.read_bytes() != server.payloads[f"/{prefix}/{name}/{f.name}"]:
                raise AssertionError(f"Wrong payload for {f}")
        if gui:
            row = rows[name]
            if not row["paused"] or row["downloaded"] != expected:
                raise AssertionError(f"Incorrect final session for {name}")
        total += expected
    if sum(server.ranges) != total:
        raise AssertionError(f"Expected {total} bytes, served {sum(server.ranges)}")
    print(f"PASS: {total:,} bytes in {len(server.ranges)} ranges, 44 files and one boundary fragment")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--cli", type=Path, help="Path to a compiled cli_debug executable")
    mode.add_argument("--gui", action="store_true", help="Run the packaged app until you quit it")
    parser.add_argument("--parent", type=Path, help="Create a disposable test folder on this volume")
    args = parser.parse_args()
    command = [APP] if args.gui else [args.cli.resolve(), "--session"]
    with tempfile.TemporaryDirectory(prefix="cps-home-") as home, \
            tempfile.TemporaryDirectory(prefix="cps-payload-", dir=args.parent) as output, \
            ThreadingHTTPServer(("127.0.0.1", 0), Fixture) as server:
        server.payloads, server.ranges = {}, []
        dest = Path(output).resolve()
        session = write_session(server, Path(home), dest)
        original = session.read_bytes()
        env = dict(os.environ, HOME=home)
        env["CPS_TORRENT_CLI_LOG"] = str(Path(home) / "fixture.log")
        env.pop("GUI_BRIDGE_DYLIB", None)
        if args.gui:
            print("Temporary library. Quit when all three rows are paused at 100%.", flush=True)
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            subprocess.run(command, env=env, check=True, timeout=None if args.gui else 60)
        finally:
            server.shutdown()
            thread.join()
        if not args.gui and session.read_bytes() != original:
            raise AssertionError("The CLI modified its input session")
        verify(server, dest, session, args.gui)


if __name__ == "__main__":
    main()
