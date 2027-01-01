#!/usr/bin/env python3
"""Feed generated movies to the real bridge and native player, entirely on loopback."""

import hashlib
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import time

from loopback_priorities import PIECE, Workload, bencode, prepare, receive, send


def video(path, codec):
    encoding = ["-c:v", "libx264", "-threads", "1", "-pix_fmt", "yuv420p"]
    if codec == "hev1":
        encoding = ["-c:v", "libx265", "-pix_fmt", "yuv420p", "-tag:v", "hev1",
                    "-x265-params", "pools=1:frame-threads=1:log-level=error"]
    if codec == "avchd":
        encoding += ["-f", "mpegts", "-mpegts_m2ts_mode", "1"]
    elif codec != "tail":
        encoding += ["-movflags", "+faststart"]
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i",
                    "testsrc2=size=640x360:rate=24", "-f", "lavfi", "-i",
                    "anullsrc=r=44100:cl=stereo", "-t", "12", *encoding,
                    "-preset", "ultrafast", "-crf", "17", "-c:a", "aac", str(path)], check=True)
    return path.read_bytes()


def serve(port, info_hash, raw, count):
    with socket.create_connection(("127.0.0.1", port), timeout=10) as peer:
        peer.settimeout(30)
        peer.sendall(b"\x13BitTorrent protocol" + bytes(8) + info_hash + b"-PR0100-000000000022")
        assert receive(peer, 68)[28:48] == info_hash
        available = ((1 << count) - 1) << (-count % 8)
        send(peer, b"\x05" + available.to_bytes((count + 7) // 8, "big"))
        send(peer, b"\x01")
        start = time.monotonic()
        sent = 0
        while True:
            length, = struct.unpack(">I", receive(peer, 4))
            assert length < 1_000_000
            data = receive(peer, length)
            if not data or data[0] != 6:
                continue
            index, offset, size = struct.unpack(">III", data[1:])
            first = index * PIECE + offset
            block = raw[first:first + size]
            assert len(block) == size
            sent += size
            # Keep the download active long enough to catch sound-only starts.
            time.sleep(max(0, start + sent * 12 / len(raw) - time.monotonic()))
            send(peer, b"\x07" + data[1:9] + block)


def run(executable, codec):
    with tempfile.TemporaryDirectory(prefix="swell-playback-") as home:
        root = Path(home).resolve()
        name = codec + (".m2ts" if codec == "avchd" else ".mp4")
        raw = video(root / name, codec)
        if codec == "avchd":
            assert len(raw) % 192 == 0 and all(byte == 0x47 for byte in raw[4::192])
        assert len(raw) > 4 * PIECE
        folder = root / "transfers"
        folder.mkdir()
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        data = prepare(folder, port, False, Workload(groups=0))
        hashes = b"".join(hashlib.sha1(raw[i:i + PIECE]).digest() for i in range(0, len(raw), PIECE))
        info = {"private": 1, "piece length": PIECE, "name": name, "length": len(raw), "pieces": hashes}
        info_hash = hashlib.sha1(bencode(info)).digest()
        source = folder / (name + ".torrent")
        source.write_bytes(bencode({"info": info}))
        blocklist = root / "loopback-only.txt"
        blocklist.write_text("0.0.0.0-127.0.0.0\n127.0.0.2-255.255.255.255\n"
                             "::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff\n")
        data["settings"].update(incomingPeersEnabled=True, dhtIndexEnabled=False, webTorrentEnabled=False,
                                network={"bindAddress": "127.0.0.1", "blocklistPath": str(blocklist)})
        data["torrents"] = [dict(name=name, path=str(source), downloadDir=str(folder), paused=False,
                                 infoHash=info_hash.hex())]
        session = root / "Library/Application Support/CpsTorrent/session.json"
        session.parent.mkdir(parents=True)
        session.write_text(json.dumps(data))
        env = dict(os.environ, HOME=str(root), CFFIXED_USER_HOME=str(root), TMPDIR=str(root) + "/",
                   GUI_BRIDGE_ALLOW_EXTERNAL="0")
        with subprocess.Popen([executable], env=env, cwd=root) as player:
            try:
                deadline = time.monotonic() + 40
                while not (root / "ready").exists():
                    if player.poll() is not None or time.monotonic() >= deadline:
                        raise RuntimeError("The test library never became ready")
                    time.sleep(0.05)
                try:
                    serve(port, info_hash, raw, len(hashes) // 20)
                except (EOFError, ConnectionResetError, BrokenPipeError):
                    pass  # The client closes its connection on completion or pause.
                if player.wait(timeout=45) != 0:
                    raise RuntimeError(f"Native playback failed for {codec}")
            finally:
                if player.poll() is None:
                    player.kill()
        assert (folder / name / name).read_bytes() == raw
        assert json.loads(session.read_text())["torrents"][0]["paused"]


if __name__ == "__main__":
    for kind in ("fast", "tail", "hev1", "avchd"):
        run(Path(sys.argv[1]).resolve(), kind)
