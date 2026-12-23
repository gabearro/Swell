"""Opt-in BEP 55 transfer with Python 3 and the libtorrent 2.x bindings.

--cli PATH runs cli_debug --session with a disposable HOME (3 MiB, about 18s).
--gui prepares an isolated session for a manually launched QA build (32 MiB,
about 3 minutes). Keep the Peers view open. The direct uTP peer should say
Holepunch. The TCP peer should change from Incoming to Relayed and back.
Add --ipv6 to either mode for an IPv6-only ::1 session. IPv4 is the default.
Use --connect-delay 15 in GUI mode to observe Incoming becoming Holepunch.
--sustained runs that same 32 MiB workload in an unattended CLI session.
Use --introduce-first to send CPS its CONNECT before the seed opens uTP.
"""

import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import select
import shlex
import signal
import socket
import struct
import subprocess
import tempfile
import time

import libtorrent as lt


HOST = "127.0.0.1"
HOST6 = "::1"
IPV6_LAST = "ffff:ffff:ffff:ffff:ffff:ffff:ffff:ffff"
# Both clients use the same exclusion ranges. Only the chosen loopback
# address is reachable, including when a peer suggests another address.
BLOCKED = {
    HOST: (("0.0.0.0", "127.0.0.0"), ("127.0.0.2", "255.255.255.255"), ("::", IPV6_LAST)),
    HOST6: (("0.0.0.0", "255.255.255.255"), ("::", "::"), ("::2", IPV6_LAST)),
}
NAME = "Direct relay transfer.bin"
PIECE = 16_384


def endpoint(host, port):
    return f"[{host}]:{port}" if host == HOST6 else f"{host}:{port}"


def choose_port(host=HOST):
    family = socket.AF_INET6 if host == HOST6 else socket.AF_INET
    for _ in range(10):
        with socket.socket(family) as tcp, socket.socket(family, socket.SOCK_DGRAM) as udp:
            tcp.bind((host, 0))
            port = tcp.getsockname()[1]
            try:
                udp.bind((host, port))
            except OSError:
                continue
            return port
    raise OSError("No available loopback port shared by TCP and UDP")


def prepare(home, port, data, host=HOST):
    seed = home / "seed"
    downloads = home / "downloads"
    session = home / "Library/Application Support/CpsTorrent/session.json"
    for folder in (seed, downloads, session.parent):
        folder.mkdir(parents=True)
    (seed / NAME).write_bytes(data)
    pieces = b"".join(hashlib.sha1(data[i:i + PIECE]).digest() for i in range(0, len(data), PIECE))
    info = {b"name": NAME.encode(), b"piece length": PIECE, b"length": len(data), b"pieces": pieces}
    torrent = home / "local.torrent"
    torrent.write_bytes(lt.bencode({b"info": info}))
    blocklist = home / "loopback-only.txt"
    blocklist.write_text("".join(f"{start}-{end}\n" for start, end in BLOCKED[host]))
    settings = {
        "network": {"bindAddress": host, "blocklistPath": str(blocklist)},
        "listenPort": str(port), "downloadDir": str(downloads),
        "dhtEnabled": False, "lsdEnabled": False, "portMappingEnabled": False,
        "webSeedEnabled": False, "trackerScrapeEnabled": False,
        "pexEnabled": True, "utpEnabled": True, "holepunchEnabled": True,
        "pauseAfterDownload": False, "encryptionMode": "prefer_encrypted",
        "downloadBandwidth": "256", "downloadBandwidthUnit": "KiB", "bandwidthPercent": "100",
    }
    entry = {"path": str(torrent), "name": NAME, "downloadDir": str(downloads), "paused": False}
    session.write_text(json.dumps({"settings": settings, "torrents": [entry]}))
    return session, torrent, hashlib.sha1(lt.bencode(info)).digest()


def wait_for_event(process, output, event, timeout):
    deadline = time.monotonic() + timeout
    while event not in output.read_bytes():
        if process.poll() is not None or time.monotonic() > deadline:
            raise RuntimeError(f"Missing CLI event: {event.decode()}")
        time.sleep(0.05)


@contextmanager
def client(cli, home, session, port, host=HOST):
    if cli is None:
        print("Launch a separate QA build with the following disposable HOME or session directory.")
        print(f"HOME={shlex.quote(str(home))}  or  -d:sessionDir={shlex.quote(str(session.parent))}")
        input(f"Press Enter when {NAME} is running on {endpoint(host, port)} ... ")
        try:
            yield
        except Exception as error:
            print(f"Transfer failed: {error}")
            raise
        finally:
            input("Quit the QA app, then press Enter to remove its temporary session ... ")
        return

    original = session.read_bytes()
    output = home / "output.log"
    env = dict(os.environ, HOME=str(home), TMPDIR=str(home),
               CPS_TORRENT_CLI_LOG=str(home / "cli.log"))
    with output.open("xb") as log:
        process = subprocess.Popen([cli, "--session"], cwd=home, env=env,
                                   stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            wait_for_event(process, output, b"[UI] Started torrent ", 15)
            if f"Listening on TCP {port}, uTP {port}" not in output.read_text(errors="replace"):
                raise RuntimeError("CLI did not bind both test transports on the requested port")
            yield
            # The main thread can report completion a poll after the last HAVE.
            wait_for_event(process, output, b"[UI] COMPLETED torrent ", 5)
        except Exception:
            print(output.read_text(errors="replace")[-2000:])
            raise
        finally:
            if process.poll() is None:
                process.send_signal(signal.SIGINT)
            try:
                process.wait(timeout=20)
            except subprocess.TimeoutExpired:
                process.terminate()
                process.wait(timeout=5)
                raise
    events = output.read_text(errors="replace")
    if process.returncode or not any(
            "(uTP:1 TCP:1)" in line and " HP:1/1" in line for line in events.splitlines()):
        raise AssertionError(f"Expected a complete download and one direct uTP introduction\n{events[-2000:]}")
    if session.read_bytes() != original:
        raise AssertionError("CLI changed the saved session")


@contextmanager
def seeding(torrent, host=HOST):
    session = lt.session({
        "listen_interfaces": endpoint(host, 0), "allow_multiple_connections_per_ip": True,
        "enable_outgoing_tcp": False, "enable_outgoing_utp": True,
        "enable_dht": False, "dht_bootstrap_nodes": "", "enable_lsd": False,
        "enable_upnp": False, "enable_natpmp": False, "enable_ip_notifier": False,
    })
    allowed = lt.ip_filter()
    for start, end in BLOCKED[host]:
        allowed.add_rule(start, end, 1)
    session.set_ip_filter(allowed)
    params = lt.add_torrent_params()
    params.ti = lt.torrent_info(str(torrent))
    params.save_path = str(torrent.parent / "seed")
    flags = lt.torrent_flags
    params.flags &= ~(flags.auto_managed | flags.paused)
    params.flags |= flags.apply_ip_filter | flags.disable_dht | flags.disable_lsd | flags.disable_pex
    handle = session.add_torrent(params)
    try:
        handle.set_upload_limit(192 * 1024)
        deadline = time.monotonic() + 15
        while not session.listen_port() or not handle.status().is_seeding:
            if time.monotonic() > deadline:
                raise TimeoutError("libtorrent did not verify the local seed")
            time.sleep(0.02)
        yield session.listen_port(), handle
    finally:
        session.remove_torrent(handle)


def read_exact(sock, size):
    data = bytearray()
    while len(data) < size:
        part = sock.recv(size - len(data))
        if not part:
            raise EOFError("TCP peer closed the control connection")
        data.extend(part)
    return bytes(data)


def receive(sock):
    size = int.from_bytes(read_exact(sock, 4), "big")
    if size > 1_000_000:
        raise ValueError(f"Oversized BitTorrent frame ({size} bytes)")
    return read_exact(sock, size)


def send(sock, frame):
    sock.sendall(struct.pack("!I", len(frame)) + frame)


def negotiate(sock, info_hash, count):
    reserved = bytearray(8)
    reserved[5] = 0x10  # BEP 10 extension protocol.
    sock.sendall(b"\x13BitTorrent protocol" + reserved + info_hash + b"-RT0001-0010RelayLab")
    reply = read_exact(sock, 68)
    if reply[28:48] != info_hash or not reply[25] & 0x10:
        raise ValueError("Wrong swarm or no extension support")
    send(sock, b"\x05" + bytes((count + 7) // 8))
    send(sock, b"\x14\x00" + lt.bencode({
        b"m": {b"ut_holepunch": 7}, b"v": b"Relay test", b"p": sock.getsockname()[1],
    }))
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        frame = receive(sock)
        if frame.startswith(b"\x14\x00"):
            extension = lt.bdecode(frame[2:])[b"m"].get(b"ut_holepunch", 0)
            if not extension:
                raise ValueError(f"No ut_holepunch extension on {sock.getpeername()}")
            return extension
    raise TimeoutError("No extended handshake")


def introduce(sock, extension, port, host=HOST):
    # BEP 55 CONNECT. Each side picks its own extension ID. The address
    # type selects a 4- or 16-byte address before the port and error code.
    ipv6 = host == HOST6
    address = socket.inet_pton(socket.AF_INET6 if ipv6 else socket.AF_INET, host)
    send(sock, bytes((20, extension, 1, int(ipv6))) + address + struct.pack("!HI", port, 0))


def exercise(link, data, handle, sustained):
    """Request only pieces the client has already verified from the direct seed."""
    count = len(data) // PIECE
    idle, active = (22, 83) if sustained else (2, 6)
    interval = 0.25
    start = time.monotonic()
    timeout = 245 if sustained else 40
    next_report = 15
    available, requested, pending = set(), set(), set()
    interested = finished = False
    choked = True
    next_request = 0
    print(f"Direct uTP download started. TCP relay idle for {idle}s (expect Incoming).", flush=True)
    while time.monotonic() - start < timeout:
        elapsed = time.monotonic() - start
        if sustained and elapsed >= next_report:
            peers = [p for p in handle.get_peer_info() if p.total_upload > 0]
            queued = sum(p.upload_queue_length for p in peers)
            print(f"{elapsed:.1f}s: {len(available)}/{count} pieces, "
                  f"{handle.status().total_payload_upload:,} payload bytes from seed, "
                  f"{len(peers)} data peers, {queued} queued uploads", flush=True)
            next_report = elapsed + 15
        if not interested and elapsed >= idle:
            send(link, b"\x02")
            interested = True
            print(f"Requesting TCP payload for {active}s (expect Relayed).", flush=True)
        if interested and not finished:
            if elapsed >= idle + active:
                if not pending:
                    if len(requested) < 4:
                        raise AssertionError("Too few TCP blocks to demonstrate a sustained upload")
                    send(link, b"\x03")
                    finished = True
                    print(f"TCP idle again (expect Incoming). Verified {len(requested) * PIECE:,} bytes.",
                          flush=True)
            elif (not choked and elapsed >= next_request and len(pending) < 4
                  and len(available) > len(requested)):
                index = min(available - requested)
                send(link, b"\x06" + struct.pack("!III", index, 0, PIECE))
                requested.add(index)
                pending.add(index)
                next_request = elapsed + interval
        if finished and elapsed >= 2 * idle + active and len(available) == count:
            if handle.status().total_payload_upload >= len(data):
                return
        if not select.select([link], [], [], 0.05)[0]:
            continue
        frame = receive(link)
        if not frame:
            continue
        kind = frame[0]
        if kind in (0, 1):
            choked = kind == 0
        elif kind == 4:
            index = struct.unpack("!I", frame[1:])[0]
            if index >= count:
                raise ValueError(f"Invalid HAVE index {index}")
            available.add(index)
        elif kind == 5:
            available.update(i for i in range(count) if frame[1 + i // 8] & (128 >> (i % 8)))
        elif kind == 7:
            index, offset = struct.unpack_from("!II", frame, 1)
            if index not in pending or offset or frame[9:] != data[index * PIECE:(index + 1) * PIECE]:
                raise AssertionError(f"Unexpected or corrupt TCP payload at piece {index}")
            pending.remove(index)
            send(link, b"\x04" + struct.pack("!I", index))
    raise TimeoutError(f"Stalled with {len(available)} of {count} pieces and {len(pending)} pending requests")


def run(cli, host=HOST, connect_delay=0, sustained=False, introduce_first=False):
    with tempfile.TemporaryDirectory(prefix="cps-holepunch-") as directory:
        home = Path(directory).resolve()
        port = choose_port(host)
        sustained = sustained or cli is None
        count = 2048 if sustained else 192
        data = os.urandom(count * PIECE)
        session, torrent, info_hash = prepare(home, port, data, host)
        target = home / "downloads" / NAME / NAME
        with client(cli, home, session, port, host), seeding(torrent, host) as (seed_port, handle):
            with socket.create_connection((host, seed_port), 5, (host, 0)) as sender, \
                    socket.create_connection((host, port), 5, (host, 0)) as receiver:
                remote_id = negotiate(sender, info_hash, count)
                local_id = negotiate(receiver, info_hash, count)
                # The TCP relay occupies the client's outbound IP allowance.
                # A CONNECT arriving here must survive that refused dial.
                if introduce_first:
                    introduce(receiver, local_id, seed_port, host)
                    print("CONNECT sent before the inbound uTP SYN.", flush=True)
                    time.sleep(0.20)
                introduce(sender, remote_id, port, host)
                deadline = time.monotonic() + 10
                while not any(p.ip[:2] == (host, port) and p.total_upload > 0 for p in handle.get_peer_info()):
                    if time.monotonic() > deadline:
                        raise TimeoutError("No direct uTP payload from the libtorrent seed")
                    time.sleep(0.02)
                if connect_delay:
                    print(f"Direct payload started. Waiting {connect_delay}s to deliver CONNECT.", flush=True)
                    time.sleep(connect_delay)
                if not introduce_first:
                    introduce(receiver, local_id, seed_port, host)
                exercise(receiver, data, handle, sustained)
        if target.read_bytes() != data:
            raise AssertionError("Downloaded bytes differ from the seed")
        print(f"PASS: libtorrent {lt.__version__}, {len(data):,} direct bytes and verified TCP relay payload")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--cli", type=Path, metavar="PATH", help="Path to a local cli_debug executable")
    mode.add_argument("--gui", action="store_true", help="Wait for a manually launched QA app")
    parser.add_argument("--ipv6", action="store_true", help="Use IPv6 loopback (::1) only")
    parser.add_argument("--sustained", action="store_true",
                        help="Use the longer 32 MiB workload with the CLI")
    order = parser.add_mutually_exclusive_group()
    order.add_argument("--introduce-first", action="store_true",
                       help="Send CPS the introduction before the seed receives its own")
    order.add_argument("--connect-delay", type=int, default=0, metavar="SECONDS",
                        help="Delay the introduction in GUI or sustained mode (0–25s)")
    args = parser.parse_args()
    if not 0 <= args.connect_delay <= 25 or (args.cli and args.connect_delay and not args.sustained):
        parser.error("--connect-delay requires --gui or --sustained and a delay between 0 and 25 seconds")
    run(args.cli.resolve(strict=True) if args.cli else None, HOST6 if args.ipv6 else HOST,
        args.connect_delay, args.sustained, args.introduce_first)
