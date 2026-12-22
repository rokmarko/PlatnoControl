#!/usr/bin/env python3
"""
Platno LAN relay: lets the Android remote talk to screen.php on the kiosk directly.

A page in Firefox cannot accept connections, so both sides connect to this relay:
  - screen.php (userscript platno-screen-lan.user.js) -> ws://127.0.0.1:8765/ws  role "screen"
  - phone (mirror.html in the app's preview pane)       -> ws://<kiosk-ip>:8765/ws role "phone"

Commands go phone -> screen; state/css/dom snapshots go screen -> all phones.
The last css/dom/state is cached and replayed to every phone that connects.

Python 3.8+, standard library only (no pip/apt packages needed on the kiosk).

HTTP routes:
  GET /ws           WebSocket endpoint
  GET /mirror.html  phone-side mirror page (served from this script's folder)
  GET /health       "ok screen=<0|1> phones=<n>"
"""

import argparse
import asyncio
import base64
import hashlib
import json
import logging
import os
import struct
import time

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
MAX_FRAME = 4 * 1024 * 1024        # largest accepted message (DOM snapshots are well below)
MAX_HEAD = 16 * 1024               # largest accepted HTTP request head
PING_EVERY = 15                    # seconds between protocol pings
IDLE_TIMEOUT = 45                  # drop a peer that sent nothing (not even a pong) for this long
QUEUE_MAX = 64                     # per-client outgoing queue; a stuck client is dropped
HELLO_TIMEOUT = 10
CACHED = ("css", "state", "settings", "dom", "scroll")    # replayed to a new phone, in this order

HERE = os.path.dirname(os.path.abspath(__file__))
STATIC = {"/mirror.html": ("mirror.html", "text/html; charset=utf-8")}

log = logging.getLogger("platno-relay")


# ---------------------------------------------------------------- websocket framing

class Closed(Exception):
    pass


async def read_frame(reader):
    """Returns (opcode, payload) of one complete message; reassembles fragments."""
    chunks, first_op = [], None
    while True:
        b1, b2 = await reader.readexactly(2)
        fin, op = b1 & 0x80, b1 & 0x0F
        masked, n = b2 & 0x80, b2 & 0x7F
        if n == 126:
            n = struct.unpack("!H", await reader.readexactly(2))[0]
        elif n == 127:
            n = struct.unpack("!Q", await reader.readexactly(8))[0]
        if n > MAX_FRAME:
            raise Closed("frame too large")
        mask = await reader.readexactly(4) if masked else None
        data = await reader.readexactly(n) if n else b""
        if mask and n:
            # XOR as one big integer: much faster than a per-byte loop for DOM snapshots.
            key = (mask * (n // 4 + 1))[:n]
            data = (int.from_bytes(data, "big") ^ int.from_bytes(key, "big")).to_bytes(n, "big")
        if op >= 0x8:                        # control frames may sit between fragments
            return op, data
        if op != 0:
            first_op, chunks = op, [data]
        else:
            chunks.append(data)
        if sum(len(c) for c in chunks) > MAX_FRAME:
            raise Closed("message too large")
        if fin:
            return first_op, b"".join(chunks)


def encode_frame(op, data=b""):
    n = len(data)
    if n < 126:
        head = struct.pack("!BB", 0x80 | op, n)
    elif n < 65536:
        head = struct.pack("!BBH", 0x80 | op, 126, n)
    else:
        head = struct.pack("!BBQ", 0x80 | op, 127, n)
    return head + data


# ---------------------------------------------------------------- relay state

class Client:
    def __init__(self, reader, writer, peer):
        self.reader, self.writer, self.peer = reader, writer, peer
        self.role = None
        self.queue = asyncio.Queue(QUEUE_MAX)
        self.last_seen = time.monotonic()
        self.closed = False

    def send_raw(self, frame):
        if self.closed:
            return
        try:
            self.queue.put_nowait(frame)
        except asyncio.QueueFull:
            log.warning("%s %s: send queue full, dropping client", self.role, self.peer)
            self.close()

    def send(self, obj):
        self.send_raw(encode_frame(0x1, json.dumps(obj, separators=(",", ":")).encode()))

    def close(self):
        if not self.closed:
            self.closed = True
            try:
                self.queue.put_nowait(None)
            except asyncio.QueueFull:
                self.writer.close()

    async def writer_loop(self):
        try:
            while True:
                frame = await self.queue.get()
                if frame is None:
                    break
                self.writer.write(frame)
                await self.writer.drain()
        except (ConnectionError, OSError):
            pass
        finally:
            self.closed = True
            try:
                self.writer.write(encode_frame(0x8, struct.pack("!H", 1000)))
            except Exception:
                pass
            self.writer.close()


class Relay:
    def __init__(self, token, screen_origins):
        self.token = token
        self.screen_origins = screen_origins
        self.screen = None
        self.phones = set()
        self.cache = {}                     # type -> last message (CACHED kinds)

    def status(self):
        return {"type": "status", "screen": self.screen is not None}

    def broadcast(self, obj):
        frame = encode_frame(0x1, json.dumps(obj, separators=(",", ":")).encode())
        for p in list(self.phones):
            p.send_raw(frame)

    def attach(self, c):
        if c.role == "screen":
            if self.screen is not None:
                log.info("screen replaced (%s -> %s)", self.screen.peer, c.peer)
                # Tell the old page so it waits before retrying: two open screen tabs
                # would otherwise keep replacing each other.
                self.screen.send({"type": "replaced"})
                self.screen.close()
            self.screen = c
            self.cache.pop("dom", None)     # the new page sends a fresh snapshot right away
            self.cache.pop("scroll", None)
            self.broadcast(self.status())
        else:
            self.phones.add(c)
            c.send(self.status())
            for kind in CACHED:
                if kind in self.cache:
                    c.send(self.cache[kind])
        log.info("%s connected from %s (phones=%d)", c.role, c.peer, len(self.phones))

    def detach(self, c):
        if c.role == "screen" and self.screen is c:
            self.screen = None
            self.broadcast(self.status())
        self.phones.discard(c)
        if c.role:
            log.info("%s disconnected %s (phones=%d)", c.role, c.peer, len(self.phones))

    def on_message(self, c, msg):
        t = msg.get("type")
        if t == "ping":
            c.send({"type": "pong", "t": msg.get("t")})
        elif c.role == "phone" and t == "command":
            if self.screen is None:
                c.send({"type": "nack", "id": msg.get("id"), "reason": "no screen"})
            else:
                self.screen.send(msg)
        elif c.role == "screen" and isinstance(t, str) and t not in ("hello", "command"):
            # Everything else the screen sends goes to all phones; the latest of each
            # CACHED kind is kept for phones that connect later.
            if t in CACHED:
                self.cache[t] = msg
            self.broadcast(msg)


# ---------------------------------------------------------------- http + upgrade

def parse_head(raw):
    lines = raw.decode("latin-1").split("\r\n")
    parts = lines[0].split(" ")
    if len(parts) < 3:
        raise ValueError("bad request line")
    headers = {}
    for line in lines[1:]:
        if ":" in line:
            k, v = line.split(":", 1)
            headers[k.strip().lower()] = v.strip()
    return parts[0], parts[1], headers


def http_response(writer, code, reason, body=b"", ctype="text/plain; charset=utf-8"):
    writer.write((
        f"HTTP/1.1 {code} {reason}\r\n"
        f"Content-Type: {ctype}\r\n"
        f"Content-Length: {len(body)}\r\n"
        "Cache-Control: no-store\r\n"
        "Connection: close\r\n\r\n").encode() + body)


def is_loopback(peer):
    host = peer[0] if isinstance(peer, tuple) else str(peer)
    return host in ("127.0.0.1", "::1") or host.startswith("::ffff:127.")


async def handle_conn(relay, reader, writer):
    peer = writer.get_extra_info("peername") or ("?", 0)
    try:
        raw = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), HELLO_TIMEOUT)
        if len(raw) > MAX_HEAD:
            raise ValueError("head too large")
        method, target, headers = parse_head(raw)
    except Exception:
        writer.close()
        return

    path = target.split("?", 1)[0]
    if method != "GET":
        http_response(writer, 405, "Method Not Allowed")
    elif path == "/health":
        body = f"ok screen={int(relay.screen is not None)} phones={len(relay.phones)}\n".encode()
        http_response(writer, 200, "OK", body)
    elif path in STATIC:
        name, ctype = STATIC[path]
        try:
            with open(os.path.join(HERE, name), "rb") as f:
                http_response(writer, 200, "OK", f.read(), ctype)
        except OSError:
            http_response(writer, 404, "Not Found")
    elif path == "/ws" and "websocket" in headers.get("upgrade", "").lower():
        await serve_ws(relay, reader, writer, peer, headers)
        return
    else:
        http_response(writer, 404, "Not Found")
    try:
        await writer.drain()
    finally:
        writer.close()


async def serve_ws(relay, reader, writer, peer, headers):
    key = headers.get("sec-websocket-key", "")
    accept = base64.b64encode(hashlib.sha1((key + WS_GUID).encode()).digest()).decode()
    writer.write((
        "HTTP/1.1 101 Switching Protocols\r\n"
        "Upgrade: websocket\r\nConnection: Upgrade\r\n"
        f"Sec-WebSocket-Accept: {accept}\r\n\r\n").encode())
    origin = headers.get("origin", "")
    host = headers.get("host", "")

    c = Client(reader, writer, f"{peer[0]}:{peer[1]}")
    wtask = asyncio.ensure_future(c.writer_loop())
    ptask = asyncio.ensure_future(pinger(c))
    try:
        # First message must be hello.
        op, data = await asyncio.wait_for(read_frame(reader), HELLO_TIMEOUT)
        hello = json.loads(data.decode()) if op == 0x1 else {}
        role = hello.get("role")
        if hello.get("type") != "hello" or role not in ("screen", "phone"):
            raise Closed("no hello")
        if role == "phone" and relay.token and hello.get("token") != relay.token:
            # Only phones need the token: the screen is already limited to this PC + platno's Origin.
            c.send({"type": "error", "reason": "bad token"})
            raise Closed("bad token")
        if role == "screen":
            # The screen runs on the kiosk itself, inside screen.php.
            if not is_loopback(peer) or (relay.screen_origins and origin not in relay.screen_origins):
                c.send({"type": "error", "reason": "screen not allowed"})
                raise Closed(f"screen refused (peer={peer[0]} origin={origin})")
        elif origin and origin != f"http://{host}":
            # Browsers always send Origin: only our own mirror page (or a non-browser client) may be a phone.
            c.send({"type": "error", "reason": "origin not allowed"})
            raise Closed(f"phone refused (origin={origin})")
        c.role = role
        relay.attach(c)

        while not c.closed:
            op, data = await read_frame(reader)
            c.last_seen = time.monotonic()
            if op == 0x8:
                break
            if op == 0x9:
                c.send_raw(encode_frame(0xA, data))
            elif op == 0x1:
                try:
                    msg = json.loads(data.decode())
                except ValueError:
                    continue
                if isinstance(msg, dict):
                    relay.on_message(c, msg)
    except Closed as e:
        log.info("%s: %s", c.peer, e)
    except (asyncio.IncompleteReadError, asyncio.TimeoutError, ConnectionError, OSError, ValueError) as e:
        log.debug("%s: connection ended: %r", c.peer, e)
    finally:
        relay.detach(c)
        ptask.cancel()
        c.close()
        await asyncio.gather(wtask, return_exceptions=True)


async def pinger(c):
    while not c.closed:
        await asyncio.sleep(PING_EVERY)
        if time.monotonic() - c.last_seen > IDLE_TIMEOUT:
            log.info("%s %s: idle, closing", c.role, c.peer)
            c.writer.close()               # unblocks the reader with an error
            return
        c.send_raw(encode_frame(0x9, b"p"))


# ---------------------------------------------------------------- main

def main():
    ap = argparse.ArgumentParser(description="Platno LAN relay")
    ap.add_argument("--bind", default=os.environ.get("PLATNO_RELAY_BIND", "0.0.0.0"))
    ap.add_argument("--port", type=int, default=int(os.environ.get("PLATNO_RELAY_PORT", "8765")))
    ap.add_argument("--token", default=os.environ.get("PLATNO_RELAY_TOKEN", ""),
                    help="shared secret phones must send (empty = no check); the screen is checked by address + Origin instead")
    ap.add_argument("--screen-origin", action="append",
                    default=None,
                    help="allowed Origin for the screen role (repeatable; default https://platno.hozana.si)")
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args()

    logging.basicConfig(level=logging.DEBUG if args.verbose else logging.INFO,
                        format="%(asctime)s %(levelname)s %(message)s")
    origins = args.screen_origin or ["https://platno.hozana.si"]
    relay = Relay(args.token, origins)

    async def run():
        server = await asyncio.start_server(
            lambda r, w: handle_conn(relay, r, w), args.bind, args.port, limit=MAX_HEAD)
        log.info("listening on %s:%d (token %s)", args.bind, args.port, "set" if args.token else "off")
        async with server:
            await server.serve_forever()

    try:
        asyncio.run(run())
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
