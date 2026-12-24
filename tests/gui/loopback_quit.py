#!/usr/bin/env python3
"""Quit from the main queue, then reopen and verify every private seed."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time

from loopback_priorities import Workload, prepare


def exercise(store, groups, repeats):
    with tempfile.TemporaryDirectory(prefix="cps-quit-") as home:
        root = Path(home).resolve()
        directory = root / "transfers"
        directory.mkdir()
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            data = prepare(directory, sock.getsockname()[1], True, Workload(groups=groups, pieces=12))
        blocklist = root / "loopback-only.txt"
        blocklist.write_text("0.0.0.0-127.0.0.0\n127.0.0.2-255.255.255.255\n"
                             "::-ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff\n")
        data["settings"].update(incomingPeersEnabled=False, dhtIndexEnabled=False,
                                network={"bindAddress": "127.0.0.1", "blocklistPath": str(blocklist)})
        session = root / "Library/Application Support/CpsTorrent/session.json"
        session.parent.mkdir(parents=True)
        session.write_text(json.dumps(data))
        env = dict(os.environ, HOME=str(root), CFFIXED_USER_HOME=str(root), TMPDIR=str(root) + "/",
                   GUI_BRIDGE_ALLOW_EXTERNAL="0")
        hashes = [row["infoHash"] for row in data["torrents"]]

        def contents():
            return {p.name: hashlib.sha256(p.read_bytes()).digest() for p in directory.glob("*.bin")}

        before = contents()
        assert len(before) == len(hashes)
        for i in range(repeats):
            mode = "restore" if i else "initial"
            run = subprocess.run([store, str(len(hashes)), mode], env=env, cwd=root,
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=30)
            end = time.monotonic_ns()
            assert run.returncode == 0 and "GUI_BRIDGE_SHUTDOWN" not in run.stdout, run.stdout
            phases = [line.split()[1:] for line in run.stdout.splitlines() if line.startswith("QUIT ")]
            assert [name for name, _ in phases] == ["request", "hidden", "joined", "terminating"], run.stdout
            start, hidden, joined, terminating = (int(stamp) for _, stamp in phases)
            assert start <= hidden <= joined <= terminating
            assert [row["infoHash"] for row in json.loads(session.read_text())["torrents"]] == hashes
            assert contents() == before
            print(f"PASS: {len(hashes)} seeds, {mode}, hidden {(hidden - start) / 1e6:.1f} ms, "
                  f"joined {(joined - start) / 1e6:.1f} ms, process exit {(end - start) / 1e6:.1f} ms",
                  flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("store", type=Path)
    parser.add_argument("--repeat", type=int, default=3, help="starts per library, including the first launch")
    args = parser.parse_args()
    if args.repeat < 2:
        parser.error("Use two or more launches so the saved limits can be checked.")
    for groups in (0, 5):
        exercise(args.store.resolve(), groups, args.repeat)
