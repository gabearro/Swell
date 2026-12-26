"""Opt-in BEP 55 transfer with Python 3 and the libtorrent 2.x bindings.

--cli PATH runs cli_debug --session with a disposable HOME (3 MiB, about 18s).
--store PATH checks live Swift peer rows using the generated store test runner.
Use run_swift_tests.sh --peer-store /absolute/path/to/Swell.app to build it.
--gui prepares an isolated session for a manually launched QA build (32 MiB,
about 3 minutes). Keep the Peers view open. The direct uTP peer should say
Holepunch. The TCP peer should change from Incoming to Relayed and back.
Add --ipv6 to either mode for an IPv6-only ::1 session. IPv4 is the default.
Use --connect-delay 15 in GUI mode to observe Incoming becoming Holepunch.
--sustained runs that same 32 MiB workload in an unattended CLI session.
Use --introduce-first to send CPS its CONNECT before the seed opens uTP.
Use --withdraw to send a BEP 10 withdrawal with that CONNECT in one write.
With a CLI built with -d:torrentHolepunchFixture, --no-incoming makes CPS
dial the relay and checks that no TCP listener is bound. By default the
seed's uTP SYN arrives before CONNECT. Add --introduce-first to reverse it.
With --store, --no-incoming turns off incoming connections in the running
GUI store after accepting the relay and before the seed dials.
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


@contextmanager
def relay_listener(host, enabled):
    """Only the restricted client must make its own outbound control connection."""
    if not enabled:
        yield None
        return
    family = socket.AF_INET6 if host == HOST6 else socket.AF_INET
    # Keep the initial uTP probe local and unanswered. The relay is TCP-only.
    with socket.socket(family) as tcp, socket.socket(family, socket.SOCK_DGRAM) as udp:
        tcp.bind((host, choose_port(host)))
        udp.bind(tcp.getsockname())
        tcp.listen(1)
        tcp.settimeout(12)
        yield tcp


def check_tcp_free(host, port, established=False):
    # Probe after startup and during the transfer. Holding this socket open
    # across startup would force a faulty client to choose a different port.
    with socket.socket(socket.AF_INET6 if host == HOST6 else socket.AF_INET) as probe:
        if established:
            # The control connection stays established on this local port.
            probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            probe.bind((host, port))
            probe.listen(1)
        except OSError as error:
            raise AssertionError(f"TCP {endpoint(host, port)} is not free with incoming off") from error


def disable_incoming(home, host, port):
    (home / "disable-incoming").touch()
    deadline = time.monotonic() + 5
    while True:
        if b"STORE saved incoming off" in (home / "store.log").read_bytes():
            try:
                check_tcp_free(host, port, established=True)
                return
            except AssertionError:
                if time.monotonic() >= deadline:
                    raise
        if time.monotonic() >= deadline:
            raise TimeoutError("The GUI did not save the incoming peer setting")
        time.sleep(0.05)


def check_unintroduced_port(host, port):
    """A BEP 55 CONNECT must authorize only the exact seed endpoint."""
    family = socket.AF_INET6 if host == HOST6 else socket.AF_INET
    with socket.socket(family, socket.SOCK_DGRAM) as probe:
        # The real seed already owns its UDP port. Send a BEP 29 SYN from
        # the same IP while its grant is unused, before the real seed dials.
        probe.bind((host, 0))
        probe.connect((host, port))
        time.sleep(0.05)
        stamp = time.monotonic_ns() // 1000 & 0xFFFFFFFF
        probe.send(struct.pack("!BBHIIIHH", 0x41, 0, 77, stamp, 0, 65535, 1, 0))
        if select.select([probe], [], [], 0.15)[0]:
            raise AssertionError("CPS replied to an unintroduced uTP port on the seed's IP")
        print("PASS: no uTP reply to an unrelated port on the seed's IP.", flush=True)


def control_peer(host, port, listener):
    if listener is None:
        return socket.create_connection((host, port), 5, (host, 0))
    check_tcp_free(host, port)
    try:
        sock, _ = listener.accept()
    except TimeoutError as error:
        raise TimeoutError("No outbound relay connection. Build cli_debug with -d:torrentHolepunchFixture.") from error
    sock.settimeout(5)
    return sock


def prepare(home, port, data, host=HOST, relay_port=None):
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
    raw_info = lt.bencode(info)
    info_hash = hashlib.sha1(raw_info).digest()
    entry = {"name": NAME, "downloadDir": str(downloads), "paused": False}
    if relay_port is None:
        entry["path"] = str(torrent)
    else:
        # A cached magnet supplies just the TCP introducer, never the seed.
        # The CLI fixture permits this x.pe only on an explicit loopback bind.
        settings.update(incomingPeersEnabled=False, encryptionMode="prefer_plaintext")
        metadata = session.parent / "Metadata"
        metadata.mkdir()
        (metadata / f"{info_hash.hex()}.info").write_bytes(raw_info)
        entry["magnetUri"] = f"magnet:?xt=urn:btih:{info_hash.hex()}&x.pe={endpoint(host, relay_port)}"
        entry["infoHash"] = info_hash.hex()
    session.write_text(json.dumps({"settings": settings, "torrents": [entry]}))
    return session, torrent, info_hash


def wait_for_event(process, output, event, timeout, interval=0.05):
    deadline = time.monotonic() + timeout
    while event not in output.read_bytes():
        if process.poll() is not None or time.monotonic() > deadline:
            raise RuntimeError(f"Missing client event: {event.decode()}")
        time.sleep(interval)


@contextmanager
def client(cli, home, session, port, host=HOST, no_incoming=False):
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
        process = subprocess.Popen([cli, "--session", "--peer-stats"], cwd=home, env=env,
                                   stdout=log, stderr=subprocess.STDOUT, start_new_session=True)
        try:
            wait_for_event(process, output, b"[UI] Started torrent ", 15)
            tcp = "disabled" if no_incoming else port
            if f"TCP {tcp}, uTP {port}" not in output.read_text(errors="replace"):
                raise RuntimeError(f"Expected client listeners TCP {tcp}, uTP {port}")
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
    if "activeInbound=1 activeOutbound=0" not in events:
        raise AssertionError("The live connection was not attributed to an inbound hole punch")
    if session.read_bytes() != original:
        raise AssertionError("CLI changed the saved session")


@contextmanager
def peer_store(executable, home, host, delay):
    """Observe actual Swift source labels while one connection stays open."""
    output = home / "store.log"
    env = dict(os.environ, HOME=str(home), TMPDIR=str(home))
    with output.open("xb") as log:
        process = subprocess.Popen([executable], cwd=home, env=env, stdout=log,
                                   stderr=subprocess.STDOUT, start_new_session=True)
        try:
            wait_for_event(process, output, b"STORE ready", 20)
            yield
            wait_for_event(process, output, b"STORE verified", 8)
        except Exception:
            print(output.read_text(errors="replace")[-2000:])
            raise
        finally:
            (home / "shutdown").touch()
            try:
                process.wait(timeout=20)
            except subprocess.TimeoutExpired:
                process.terminate()
                process.wait(timeout=5)
                raise
    labels = {"uTP": [], "TCP": []}
    tokens = {}
    events = output.read_text(errors="replace")
    if "STORE synchronized upload" not in events:
        raise AssertionError("Expected live matching peer and sidebar upload rates")
    for row in events.splitlines():
        if not row.startswith("ROW "):
            continue
        _, transport, identity, label = row.split(" ", 3)
        if tokens.setdefault(transport, identity) != identity:
            raise AssertionError(f"{transport} was reconnected while its label changed")
        labels[transport].append(label)
    incoming = "Incoming IPv6" if host == HOST6 else "Incoming IPv4"
    if process.returncode or not labels["uTP"] or labels["uTP"][-1] != "Holepunch":
        raise AssertionError(f"Missing confirmed hole punch {labels}")
    if delay >= 2 and labels["uTP"] != [incoming, "Holepunch"]:
        raise AssertionError(f"Expected a late introduction on the same connection {labels}")
    tcp = labels["TCP"]
    if not tcp or tcp[0] != incoming or "Relayed" not in tcp or tcp[-1] != incoming:
        raise AssertionError(f"TCP introducer must return to its idle label {labels}")
    for transport, changes in labels.items():
        print(f"PASS: Swift {transport} labels on one connection {' → '.join(changes)}")


@contextmanager
def seeding(torrent, host=HOST, *, tcp=False, upload_limit=192 * 1024):
    settings = {
        "listen_interfaces": endpoint(host, 0), "allow_multiple_connections_per_ip": True,
        "enable_outgoing_tcp": tcp, "enable_outgoing_utp": not tcp,
        "enable_dht": False, "dht_bootstrap_nodes": "", "enable_lsd": False,
        "enable_upnp": False, "enable_natpmp": False, "enable_ip_notifier": False,
    }
    if tcp:
        settings["outgoing_interfaces"] = host
    session = lt.session(settings)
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
        if upload_limit:
            handle.set_upload_limit(upload_limit)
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


def negotiate(sock, info_hash, count, expected_port=None):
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
            handshake = lt.bdecode(frame[2:])
            if expected_port is not None and handshake.get(b"p") != expected_port:
                raise AssertionError("CPS did not advertise its bound uTP port to the relay")
            extension = handshake[b"m"].get(b"ut_holepunch", 0)
            if not extension:
                raise ValueError(f"No ut_holepunch extension on {sock.getpeername()}")
            return extension
    raise TimeoutError("No extended handshake")


def introduce(sock, extension, port, host=HOST, withdraw=False):
    # BEP 55 CONNECT. Each side picks its own extension ID. The address
    # type selects a 4- or 16-byte address before the port and error code.
    ipv6 = host == HOST6
    address = socket.inet_pton(socket.AF_INET6 if ipv6 else socket.AF_INET, host)
    connect = bytes((20, extension, 1, int(ipv6))) + address + struct.pack("!HI", port, 0)
    if withdraw:
        disable = b"\x14\x00" + lt.bencode({b"m": {b"ut_holepunch": 0}})
        sock.sendall(struct.pack("!I", len(connect)) + connect + struct.pack("!I", len(disable)) + disable)
    else:
        send(sock, connect)


def wait_for_held_greeting(handle, host, port):
    """Wait for a seed-initiated dial and reject any early BitTorrent greeting."""
    deadline = time.monotonic() + 5
    pending_since = None
    while time.monotonic() < deadline:
        # The seed has outgoing TCP disabled. CPS may hold the SYN before
        # sending STATE or defer the BitTorrent handshake until CONNECT.
        peer = next((p for p in handle.get_peer_info()
                     if p.ip[:2] == (host, port) and p.flags & lt.peer_info.outgoing_connection), None)
        if peer is not None:
            if not peer.flags & (lt.peer_info.connecting | lt.peer_info.handshake) or peer.total_upload:
                raise AssertionError("CPS accepted the seed before its BEP 55 CONNECT")
            if pending_since is None:
                pending_since = time.monotonic()
            elif time.monotonic() - pending_since >= 0.15:
                print("Seed dial pending. No BitTorrent greeting before CONNECT.", flush=True)
                return
        elif pending_since is not None:
            raise AssertionError("CPS discarded the incoming uTP connection before CONNECT")
        time.sleep(0.01)
    raise TimeoutError("The seed did not start its outgoing uTP connection")


def exercise(link, data, handle, sustained, idle_label="Incoming"):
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
    print(f"Direct uTP download started. TCP relay idle for {idle}s (expect {idle_label}).", flush=True)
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
                    print(f"TCP idle again (expect {idle_label}). Verified {len(requested) * PIECE:,} bytes.",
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


def run(cli, host=HOST, connect_delay=0, sustained=False, introduce_first=False, store=None,
        withdraw=False, no_incoming=False):
    with tempfile.TemporaryDirectory(prefix="cps-holepunch-") as directory, \
            relay_listener(host, no_incoming and not store) as listener:
        home = Path(directory).resolve()
        port = choose_port(host)
        sustained = sustained or (cli is None and store is None)
        count = 2048 if sustained else 192
        data = os.urandom(count * PIECE)
        relay_port = listener.getsockname()[1] if listener is not None else None
        session, torrent, info_hash = prepare(home, port, data, host, relay_port)
        target = home / "downloads" / NAME / NAME
        context = peer_store(store, home, host, connect_delay) if store else client(
            cli, home, session, port, host, no_incoming)
        with context, seeding(torrent, host) as (seed_port, handle):
            with control_peer(host, port, listener) as receiver, \
                    socket.create_connection((host, seed_port), 5, (host, 0)) as sender:
                remote_id = negotiate(sender, info_hash, count)
                local_id = negotiate(receiver, info_hash, count, port if no_incoming else None)
                if store and no_incoming:
                    disable_incoming(home, host, port)
                # The TCP relay occupies the client's outbound IP allowance.
                # A CONNECT arriving here must survive that refused dial.
                if introduce_first:
                    introduce(receiver, local_id, seed_port, host, withdraw)
                    print("CONNECT sent before the inbound uTP SYN.", flush=True)
                    if no_incoming:
                        check_unintroduced_port(host, port)
                    else:
                        time.sleep(0.20)
                introduce(sender, remote_id, port, host)
                if no_incoming and not introduce_first:
                    wait_for_held_greeting(handle, host, port)
                    introduce(receiver, local_id, seed_port, host, withdraw)
                deadline = time.monotonic() + 10
                while not any(p.ip[:2] == (host, port) and p.total_upload > 0 for p in handle.get_peer_info()):
                    if time.monotonic() > deadline:
                        raise TimeoutError("No direct uTP payload from the libtorrent seed")
                    time.sleep(0.02)
                if connect_delay:
                    print(f"Direct payload started. Waiting {connect_delay}s to deliver CONNECT.", flush=True)
                    time.sleep(connect_delay)
                if not introduce_first and not no_incoming:
                    introduce(receiver, local_id, seed_port, host, withdraw)
                if no_incoming:
                    check_tcp_free(host, port, established=bool(store))
                    print("PASS: TCP listener closed while the relay stayed connected.", flush=True)
                exercise(receiver, data, handle, sustained, "Magnet" if listener else "Incoming")
        if store and no_incoming:
            if json.loads(session.read_text())["settings"]["incomingPeersEnabled"]:
                raise AssertionError("The GUI did not persist the disabled listener")
            family = "IPv6" if host == HOST6 else "IPv4"
            status = f"TCP off · uTP {port} ({family})"
            if status not in (home / "store.log").read_text(errors="replace"):
                raise AssertionError(f"Local socket report should show {status}")
            print(f"PASS: GUI socket report matches {status}")
        if target.read_bytes() != data:
            raise AssertionError("Downloaded bytes differ from the seed")
        print(f"PASS: libtorrent {lt.__version__}, {len(data):,} direct bytes and verified TCP relay payload")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--cli", type=Path, metavar="PATH", help="Path to a local cli_debug executable")
    mode.add_argument("--store", type=Path, metavar="PATH", help="Path to the Swift peer store test runner")
    mode.add_argument("--gui", action="store_true", help="Wait for a manually launched QA app")
    parser.add_argument("--ipv6", action="store_true", help="Use IPv6 loopback (::1) only")
    parser.add_argument("--no-incoming", action="store_true",
                        help="Disable ordinary incoming peers at startup (--cli) or after the relay connects (--store)")
    parser.add_argument("--withdraw", action="store_true",
                        help="Withdraw relay support immediately after sending CONNECT to CPS")
    parser.add_argument("--sustained", action="store_true",
                        help="Use the longer 32 MiB workload with the CLI")
    order = parser.add_mutually_exclusive_group()
    order.add_argument("--introduce-first", action="store_true",
                       help="Send CPS the introduction before the seed receives its own")
    order.add_argument("--connect-delay", type=int, default=0, metavar="SECONDS",
                        help="Delay the introduction in GUI, Swift store or sustained mode (0–25s)")
    args = parser.parse_args()
    if args.no_incoming and (args.gui or args.connect_delay):
        parser.error("--no-incoming requires --cli or --store and cannot delay CONNECT until after payload")
    limit = 5 if args.store and not args.sustained else 25
    if not 0 <= args.connect_delay <= limit or (args.cli and args.connect_delay and not args.sustained):
        parser.error(f"--connect-delay requires --gui, --store or --sustained and a delay of 0–{limit} seconds")
    if args.store and not Path(os.environ.get("GUI_BRIDGE_DYLIB", "")).is_file():
        parser.error("--store requires GUI_BRIDGE_DYLIB from the Swell bundle")
    run(args.cli.resolve(strict=True) if args.cli else None, HOST6 if args.ipv6 else HOST,
        args.connect_delay, args.sustained, args.introduce_first, args.store.resolve(strict=True) if args.store else None,
        args.withdraw, args.no_incoming)
