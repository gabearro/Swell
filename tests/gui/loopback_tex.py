#!/usr/bin/env python3
"""Check BEP 10/28 with an independent Python peer on 127.0.0.1.

Use a running QA torrent with confirmed metadata, a free loopback peer slot
and plaintext TCP allowed. Enable tracker exchange unless testing --disabled
or --private. Pass the wire info hash, the client's port, and optionally
repeat --expect-tracker URL for the exact verified list. URL values never
become network destinations for this program. By default, offer only a local
HTTP endpoint which a production client must reject. Use --hold 30 for GUI
inspection. --offer-ubuntu also offers the official Ubuntu tracker for one
specific Ubuntu server torrent missing its primary tracker. In that mode the
tested client can make a real announce to the public tracker.

For a self-contained positive test instead, use --engine-test PATH with
the compiled test_tracker_exchange_interop binary from cps-bittorrent.
Only that explicitly launched test fixture is sent its second tracker,
a .invalid URL mapped directly to its private loopback HTTP service.
"""

import argparse
import asyncio
import hashlib
import json
import re
import struct
from urllib.parse import urlsplit

from loopback_dht_index import PROTOCOL, EXTENSIONS, decode, encode, frame


HOST = "127.0.0.1"
UBUNTU_HASH = "a3b4136a174e30b121a6bb6ab75b577ea7eda5f3"
UBUNTU_TRACKER = b"https://torrent.ubuntu.com/announce"
PEER = b"-TX0001-localtest001"
TEX = 47  # Our receive ID deliberately differs from CpsTorrent's.


def tracker_hash(urls):
    # The client only shares conventional safe announce paths, without
    # credentials, parameters or fragments. Check that before reporting.
    values = []
    for url in urls:
        parts = urlsplit(url)
        assert parts.scheme in (b"http", b"https", b"udp") and parts.hostname
        assert not parts.username and not parts.password and b"@" not in parts.netloc
        assert not parts.query and not parts.fragment and parts.path in (
            b"", b"/", b"/announce", b"/announce.php"
        )
        values.append(parts.scheme.lower() + b"://" + parts.netloc.lower() + parts.path)
    assert len(set(values)) == len(values), "Duplicate trackers in added"
    return hashlib.sha1(b"".join(sorted(values))).digest()


async def extended(reader):
    while True:
        size, = struct.unpack("!I", await reader.readexactly(4))
        if size > 1_048_576:
            raise ValueError("Unexpected peer frame size")
        data = await reader.readexactly(size)
        if data[:1] == b"\x14":
            return data[1], decode(data[2:])


async def verify(reader, writer, options, trap):
    target = bytes.fromhex(options.info_hash)
    writer.write(PROTOCOL + EXTENSIONS + target + PEER)
    await writer.drain()
    remote = await reader.readexactly(68)
    assert remote.startswith(PROTOCOL) and remote[28:48] == target and remote[25] & 16
    local = f"http://{HOST}:{trap.sockets[0].getsockname()[1]}/announce".encode()
    suggestions = [local]
    if getattr(options, "fixture_url", None):
        suggestions.insert(0, options.fixture_url)
    if getattr(options, "offer_ubuntu", False):
        assert target == bytes.fromhex(UBUNTU_HASH) and not (options.private or options.disabled)
        suggestions.insert(0, UBUNTU_TRACKER)
    hello = {b"m": {b"lt_tex": TEX}, b"tr": tracker_hash(suggestions), b"v": b"Loopback TEX check"}
    writer.write(frame(20, b"\x00" + encode(hello)))
    await writer.drain()
    code, greeting = await extended(reader)
    assert code == 0, "Expected BEP 10 extension handshake"
    assigned = greeting.get(b"m", {}).get(b"lt_tex", 0)
    digest = greeting.get(b"tr")
    if options.private or options.disabled:
        assert not assigned and digest is None, "Inactive tracker exchange advertised to peer"
        return {"negotiated": False, "private": options.private}
    assert isinstance(assigned, int) and 1 <= assigned <= 255 and assigned != TEX
    assert isinstance(digest, bytes) and len(digest) == 20
    urls = []
    if digest != tracker_hash([]):
        code, message = await extended(reader)
        assert code == TEX, "Wrong directional extension ID"
        assert set(message) == {b"added"} and isinstance(message[b"added"], list)
        urls = message[b"added"]
        assert 1 <= len(urls) <= 32 and all(isinstance(url, bytes) for url in urls)
    assert digest == tracker_hash(urls), "The initial list did not match the binary tr digest"
    if getattr(options, "offer_ubuntu", False):
        assert UBUNTU_TRACKER not in urls, "Use a test torrent missing the Ubuntu primary tracker"
    if options.expect_tracker:
        assert sorted(urls) == sorted(url.encode() for url in options.expect_tracker)
    # Send on their negotiated ID. They must send on ours.
    writer.write(frame(20, bytes([assigned]) + encode({b"added": suggestions})))
    await writer.drain()
    return {"negotiated": True, "remoteID": assigned, "localID": TEX,
            "verifiedUrls": len(urls), "digestMatched": True, "localSuggestionsSent": 1,
            "ubuntuTrackerOffered": UBUNTU_TRACKER in suggestions}


async def run(options, fixture=None):
    contacted = asyncio.Event()

    def unexpected_http(_, writer):
        contacted.set()
        writer.close()

    async with await asyncio.start_server(unexpected_http, HOST, 0) as trap:
        reader, writer = await asyncio.wait_for(asyncio.open_connection(HOST, options.port), 5)
        try:
            result = await asyncio.wait_for(verify(reader, writer, options, trap), 10)
            if fixture:
                response = await asyncio.wait_for(fixture.stdout.readline(), 10)
                assert response.strip() == b"VERIFIED " + options.fixture_url
                result["learnedTrackerVerified"] = True
            print(json.dumps(result), flush=True)
            try:
                await asyncio.wait_for(contacted.wait(), options.hold)
            except asyncio.TimeoutError:
                pass
            assert not contacted.is_set(), "A peer-suggested loopback tracker was contacted"
            print(json.dumps({"localTrackerContacts": 0, "ok": True}), flush=True)
        finally:
            writer.close()
            await writer.wait_closed()


async def run_with_engine(options):
    process = await asyncio.create_subprocess_exec(
        options.engine_test, "--probe", stdout=asyncio.subprocess.PIPE
    )
    try:
        hello = await asyncio.wait_for(process.stdout.readline(), 12)
        match = re.fullmatch(
            rb"CPS_TEX_PROBE (\d{1,5}) ([a-fA-F0-9]{40}) "
            rb"(http://tex-a\.invalid:\d{1,5}/announce) (http://tex-b\.invalid:\d{1,5}/announce)",
            hello.strip(),
        )
        assert match, "Expected the test_tracker_exchange_interop fixture"
        options.port = int(match[1])
        assert 1 <= options.port <= 65535
        options.info_hash = match[2].decode("ascii")
        options.expect_tracker = [match[3].decode("ascii")]
        options.fixture_url = match[4]
        await run(options, process)
    finally:
        # The fixture has its own deadline and cleans its temporary storage.
        exited = await asyncio.wait_for(process.wait(), 30)
    assert exited == 0, "CPS fixture did not shut down cleanly"
    print((await process.stdout.read()).decode("ascii").strip())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    target = parser.add_mutually_exclusive_group(required=True)
    target.add_argument("--port", type=int)
    target.add_argument("--engine-test", metavar="PATH")
    parser.add_argument("--info-hash", help="40 hexadecimal digits")
    parser.add_argument("--expect-tracker", action="append", default=[])
    parser.add_argument("--hold", type=float, default=1.5)
    parser.add_argument("--offer-ubuntu", action="store_true",
                        help=f"Offer the Ubuntu HTTPS tracker only for --info-hash {UBUNTU_HASH}")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--private", action="store_true")
    mode.add_argument("--disabled", action="store_true")
    args = parser.parse_args()
    if args.offer_ubuntu and (args.engine_test or args.private or args.disabled or
                              (args.info_hash or "").lower() != UBUNTU_HASH):
        parser.error(f"--offer-ubuntu requires an enabled public test transfer with --info-hash {UBUNTU_HASH}")
    if args.engine_test:
        if args.info_hash or args.private or args.disabled or args.expect_tracker or args.hold > 5:
            parser.error("--engine-test supplies its own public test peer and supports --hold up to 5")
    elif not 1 <= args.port <= 65535 or not re.fullmatch(r"[a-fA-F0-9]{40}", args.info_hash or ""):
        parser.error("Use a TCP port in 1..65535 and a 40-digit hexadecimal wire hash")
    if not 0.1 <= args.hold <= 300 or args.expect_tracker and (args.private or args.disabled):
        parser.error("Use --hold 0.1..300 and only expect trackers for an enabled public transfer")
    if not __debug__:
        parser.error("Run with Python assertions enabled")
    asyncio.run(run_with_engine(args) if args.engine_test else run(args))


if __name__ == "__main__":
    main()
