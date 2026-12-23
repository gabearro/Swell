"""Loopback-only DHT index and download fixture for a disposable GUI QA build.

Run with --port PORT and bootstrap the test DHT solely from 127.0.0.1:PORT.
Use prefer_plaintext, disable unrelated discovery, and allow this loopback
endpoint in the QA build. Wait for both metadata events. Only the public
name should appear in the index, with zero announce_peer events before Add.
After adding it, run --verify DOWNLOAD_DIRECTORY in a separate process.
Ctrl-C prints the server totals. No session or payload files are created.

To check Peers > History, quit that QA build, restart this server on the
same port with --peer-history and reopen the saved transfer. Leave uTP
off. A TCP endpoint resets the first greeting. The next plain lookup
returns a working endpoint. A BEP 33 scrape returns just a seed estimate.
Expect two attempts, one successful handshake and a TCP handshake reset.
"""

import argparse
import asyncio
from contextlib import AsyncExitStack
from collections import Counter
import hashlib
import json
from pathlib import Path
import signal
import socket
import struct


HOST = "127.0.0.1"
NODE = b"CPS-DHT-index-node01"
PEER = b"-CP0001-ipv4loopback"
PROTOCOL = b"\x13BitTorrent protocol"
EXTENSIONS = b"\0\0\0\0\0\x10\0\0"
METADATA_ID = 7
BLOCK = 16_384
PIECE = 4 * BLOCK
NAME = "DHT Index Sample.bin"
PRIVATE_NAME = "DHT Index Private.bin"
PAYLOAD = hashlib.shake_256(b"CpsTorrent DHT index fixture").digest(3 * 1024**2 + 317)
HASHES = b"".join(hashlib.sha1(PAYLOAD[i:i + PIECE]).digest()
                  for i in range(0, len(PAYLOAD), PIECE))


def report(event, **details):
    print(json.dumps(dict(event=event, **details)), flush=True)


def encode(value):
    if isinstance(value, bytes):
        return str(len(value)).encode() + b":" + value
    if isinstance(value, int):
        return b"i%de" % value
    if isinstance(value, list):
        return b"l" + b"".join(map(encode, value)) + b"e"
    return b"d" + b"".join(encode(k) + encode(value[k]) for k in sorted(value)) + b"e"


def decode(data):
    """Read one bencoded query or metadata request."""
    pos = 0

    def read(depth=0):
        nonlocal pos
        if depth > 16:
            raise ValueError("Nested request")
        tag = data[pos]
        pos += 1
        if tag in b"dl":
            value = {} if tag == ord("d") else []
            while data[pos] != ord("e"):
                item = read(depth + 1)
                if isinstance(value, dict):
                    value[item] = read(depth + 1)
                else:
                    value.append(item)
            pos += 1
            return value
        if tag == ord("i"):
            end = data.index(b"e", pos)
            pos, start = end + 1, pos
            return int(data[start:end])
        start = data.index(b":", pos) + 1
        size = int(data[pos - 1:start - 1])
        if size < 0 or start + size > len(data):
            raise ValueError("Invalid byte string")
        pos = start + size
        return data[start:pos]

    result = read()
    if pos != len(data):
        raise ValueError("Trailing bytes")
    return result


def metadata(name, private=False):
    info = {b"name": name.encode(), b"piece length": PIECE,
            b"length": len(PAYLOAD), b"pieces": HASHES}
    if private:
        info[b"private"] = 1
    return encode(info)


PUBLIC = metadata(NAME)
PRIVATE = metadata(PRIVATE_NAME, True)
PUBLIC_HASH = hashlib.sha1(PUBLIC).digest()
PRIVATE_HASH = hashlib.sha1(PRIVATE).digest()
TORRENTS = {PUBLIC_HASH: PUBLIC, PRIVATE_HASH: PRIVATE}


def frame(kind, payload=b""):
    return struct.pack("!IB", len(payload) + 1, kind) + payload


class Fixture(asyncio.DatagramProtocol):
    def __init__(self, seed):
        self.seed = seed
        self.reset_port = None
        self.counts = Counter()
        self.tasks = set()

    def connection_made(self, transport):
        self.udp = transport

    def datagram_received(self, data, addr):
        if addr[0] != HOST or len(data) > 4096:
            return
        try:
            request = decode(data)
            if request[b"y"] != b"q":
                return
            query = request[b"q"].decode("ascii")
            args = request[b"a"]
            tx = request[b"t"]
            target = args.get(b"info_hash", b"")
            self.counts[query] += 1
            scrape = bool(args.get(b"scrape", 0))
            report(query, hash=target.hex(), announces=self.counts["announce_peer"],
                   read_only=request.get(b"ro", 0), scrape=scrape)
            result = {b"id": NODE}
            if query == "sample_infohashes":
                result.update({b"interval": 5, b"num": 2, b"nodes": b"",
                               b"samples": PUBLIC_HASH + PRIVATE_HASH})
            elif query == "find_node":
                result[b"nodes"] = b""
            elif query == "get_peers":
                result[b"token"] = b"fixture"
                if self.reset_port and target == PUBLIC_HASH and scrape:
                    # Two set bits approximate one seed. Keep values out of
                    # this reply, as in libtorrent's scrape implementation.
                    result.update({b"BFpe": bytes(256), b"BFsd": b"\x03" + bytes(255)})
                elif target in TORRENTS:
                    port = self.port
                    if self.reset_port and target == PUBLIC_HASH and not self.counts["resets"]:
                        port = self.reset_port
                    result[b"values"] = [socket.inet_aton(HOST) + struct.pack("!H", port)]
                else:
                    result[b"nodes"] = b""
            elif query not in ("ping", "announce_peer"):
                self.udp.sendto(encode({b"t": tx, b"y": b"e", b"e": [204, b"Unknown method"]}), addr)
                return
            self.udp.sendto(encode({b"t": tx, b"y": b"r", b"r": result}), addr)
        except (ValueError, KeyError, TypeError, IndexError, AttributeError) as error:
            report("invalid_query", error=str(error))

    def accept(self, reader, writer):
        task = asyncio.create_task(self.peer(reader, writer))
        self.tasks.add(task)
        task.add_done_callback(self.tasks.discard)

    async def peer(self, reader, writer):
        sent = 0
        try:
            if writer.get_extra_info("peername")[0] != HOST:
                return
            hello = await asyncio.wait_for(reader.readexactly(68), 10)
            target = hello[28:48]
            if not hello.startswith(PROTOCOL) or target not in TORRENTS:
                report("unsupported_handshake", expected="prefer_plaintext")
                return
            if writer.get_extra_info("sockname")[1] == self.reset_port:
                # Abort only the fixture's own accepted loopback connection.
                writer.get_extra_info("socket").setsockopt(
                    socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                self.counts["resets"] += 1
                report("reset", hash=target.hex(), port=self.reset_port)
                return
            info = TORRENTS[target]
            seed = self.seed and target == PUBLIC_HASH
            self.counts["peers"] += 1
            report("peer", hash=target.hex(), private=target == PRIVATE_HASH)
            writer.write(PROTOCOL + EXTENSIONS + target + PEER)
            if seed:
                pieces = len(HASHES) // 20
                bits = (pieces + 7) // 8
                full = ((1 << pieces) - 1) << (bits * 8 - pieces)
                writer.write(frame(5, full.to_bytes(bits, "big")))
            if hello[25] & 0x10:
                ext = {b"m": {b"ut_metadata": METADATA_ID}, b"metadata_size": len(info),
                       b"reqq": 128, b"v": b"CpsTorrent loopback"}
                writer.write(frame(20, b"\0" + encode(ext)))
            await writer.drain()

            reply_id = 0
            unchoked = False
            while True:
                size, = struct.unpack("!I", await asyncio.wait_for(reader.readexactly(4), 90))
                if size == 0:
                    continue
                if size > 1_048_576:
                    raise ValueError("Oversized peer message")
                msg = await asyncio.wait_for(reader.readexactly(size), 10)
                if msg.startswith(b"\x14\0"):
                    methods = decode(msg[2:]).get(b"m", {})
                    reply_id = methods.get(b"ut_metadata", reply_id)
                elif msg.startswith(bytes((20, METADATA_ID))) and 0 < reply_id < 256:
                    request = decode(msg[2:])
                    if request[b"msg_type"] != 0:
                        continue
                    index = request[b"piece"]
                    # This fixture's entire info dictionary fits in one BEP 9 block.
                    if index == 0:
                        header = {b"msg_type": 1, b"piece": 0, b"total_size": len(info)}
                        packet = encode(header) + info
                        self.counts["metadata"] += 1
                        report("metadata", hash=target.hex(), private=target == PRIVATE_HASH,
                               announces=self.counts["announce_peer"])
                    else:
                        packet = encode({b"msg_type": 2, b"piece": index})
                    writer.write(frame(20, bytes([reply_id]) + packet))
                elif msg == b"\x02" and seed and not unchoked:
                    writer.write(frame(1))
                    unchoked = True
                elif msg[0] == 6 and unchoked:
                    index, begin, length = struct.unpack("!III", msg[1:])
                    start = index * PIECE + begin
                    if not (0 < length <= BLOCK and begin + length <= PIECE and
                            start + length <= len(PAYLOAD)):
                        raise ValueError("Invalid block request")
                    writer.write(frame(7, msg[1:9] + PAYLOAD[start:start + length]))
                    if not sent:
                        report("payload", hash=target.hex())
                    sent += length
                    self.counts["bytes"] += length
                await writer.drain()
        except (asyncio.IncompleteReadError, asyncio.TimeoutError, ConnectionError):
            pass
        except (ValueError, KeyError, TypeError, IndexError, AttributeError, struct.error) as error:
            report("invalid_message", error=str(error))
        finally:
            writer.close()
            if sent:
                report("peer_closed", bytes=sent)


async def serve(port, seed, peer_history=False):
    loop = asyncio.get_running_loop()
    stop = asyncio.Event()
    for sig in (signal.SIGINT, signal.SIGTERM):
        loop.add_signal_handler(sig, stop.set)
    fixture = Fixture(seed)
    async with AsyncExitStack() as stack:
        server = await stack.enter_async_context(await asyncio.start_server(fixture.accept, HOST, 0))
        fixture.port = server.sockets[0].getsockname()[1]
        if peer_history:
            reset = await stack.enter_async_context(await asyncio.start_server(fixture.accept, HOST, 0))
            fixture.reset_port = reset.sockets[0].getsockname()[1]
        udp, _ = await loop.create_datagram_endpoint(lambda: fixture, local_addr=(HOST, port))
        try:
            report("ready", host=HOST, port=udp.get_extra_info("sockname")[1], peer_port=fixture.port,
                   node_id=NODE.hex(), name=NAME, hash=PUBLIC_HASH.hex(), private_name=PRIVATE_NAME,
                   private_hash=PRIVATE_HASH.hex(), bytes=len(PAYLOAD), seed=seed,
                   reset_port=fixture.reset_port)
            await stop.wait()
        finally:
            udp.close()
            server.close()
            if peer_history:
                reset.close()
            for task in fixture.tasks:
                task.cancel()
            await asyncio.gather(*fixture.tasks, return_exceptions=True)
            report("summary", counts=dict(fixture.counts), announces=fixture.counts["announce_peer"])


def verify(path):
    # The GUI can place a single file inside a same-named torrent directory.
    for _ in range(2):
        if path.is_dir():
            path /= NAME
    if not path.is_file() or path.stat().st_size != len(PAYLOAD) or path.read_bytes() != PAYLOAD:
        raise SystemExit(f"Missing, incomplete or different payload at {path}")
    report("verified", path=str(path), hash=PUBLIC_HASH.hex(), bytes=len(PAYLOAD))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--port", type=int, help="UDP bootstrap port on localhost, 0 for automatic")
    mode.add_argument("--verify", type=Path, help="Compare a downloaded file or directory and exit")
    parser.add_argument("--metadata-only", action="store_true", help="Serve only DHT and metadata")
    parser.add_argument("--peer-history", action="store_true", help="Exercise a TCP reset and a healthy peer")
    args = parser.parse_args()
    if args.verify is not None:
        verify(args.verify)
    elif not 0 <= args.port <= 65535:
        parser.error("--port must be in 0..65535")
    else:
        asyncio.run(serve(args.port, not args.metadata_only, args.peer_history))
