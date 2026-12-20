#!/usr/bin/env python3
"""wk_eval.py HOST:PORT 'js expression' - evaluate JS in a WPE WebKit page via
the remote inspector HTTP server (WEBKIT_INSPECTOR_HTTP_SERVER). Stdlib only."""
import base64, json, os, socket, struct, sys, re, urllib.request

def ws_connect(host, port, path):
    s = socket.create_connection((host, port), timeout=10)
    key = base64.b64encode(os.urandom(16)).decode()
    s.sendall((f"GET {path} HTTP/1.1\r\nHost: {host}:{port}\r\nUpgrade: websocket\r\n"
               f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
    head = b""
    while b"\r\n\r\n" not in head:
        head += s.recv(1)
    if b" 101 " not in head.split(b"\r\n")[0]:
        raise SystemExit("handshake failed: " + head.decode(errors="replace"))
    return s

def ws_send(s, text):
    data = text.encode(); mask = os.urandom(4); n = len(data)
    hdr = bytes([0x81]) + (bytes([0x80 | n]) if n < 126 else
          bytes([0x80 | 126]) + struct.pack("!H", n) if n < 65536 else bytes([0x80 | 127]) + struct.pack("!Q", n))
    s.sendall(hdr + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))

def recv_exact(s, n):
    buf = b""
    while len(buf) < n:
        d = s.recv(n - len(buf))
        if not d: raise EOFError
        buf += d
    return buf

def ws_recv(s):
    msg = b""
    while True:
        b1, b2 = recv_exact(s, 2); n = b2 & 0x7F
        if n == 126: n = struct.unpack("!H", recv_exact(s, 2))[0]
        elif n == 127: n = struct.unpack("!Q", recv_exact(s, 8))[0]
        if b2 & 0x80: mask = recv_exact(s, 4)
        payload = recv_exact(s, n)
        if b2 & 0x80: payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
        op = b1 & 0x0F
        if op == 8: raise EOFError
        if op in (1, 0): msg += payload
        if b1 & 0x80 and op in (0, 1): return json.loads(msg)

def main():
    hp, expr = sys.argv[1], sys.argv[2]
    host, port = hp.split(":"); port = int(port)
    page = urllib.request.urlopen(f"http://{hp}/", timeout=10).read().decode()
    path = re.search(r"/socket/[^']+", page).group(0)
    s = ws_connect(host, port, path)
    target = None
    while target is None:           # the page target is announced first
        m = ws_recv(s)
        if m.get("method") == "Target.targetCreated":
            t = m["params"]["targetInfo"]
            if t.get("type") == "page": target = t["targetId"]
    inner = {"id": 1, "method": "Runtime.evaluate",
             "params": {"expression": expr, "returnByValue": True, "awaitPromise": True}}
    ws_send(s, json.dumps({"id": 100, "method": "Target.sendMessageToTarget",
                           "params": {"targetId": target, "message": json.dumps(inner)}}))
    while True:
        m = ws_recv(s)
        if m.get("method") == "Target.dispatchMessageFromTarget":
            r = json.loads(m["params"]["message"])
            if r.get("id") == 1:
                res = r.get("result", {})
                if res.get("wasThrown"): print("THROWN:", json.dumps(res["result"])); sys.exit(1)
                print(json.dumps(res.get("result", {}).get("value", res.get("result"))))
                return
        elif m.get("id") == 100 and "error" in m:
            raise SystemExit("error: " + json.dumps(m["error"]))

main()
