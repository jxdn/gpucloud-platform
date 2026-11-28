"""Web shell smoke test for e2e.sh (spec 09 §11.4 step 11).

Opens the hub's web shell WebSocket through the gateway with a session cookie
and the matching Origin, waits for the {"type":"ready"} frame, sends a command
and waits until the expected text shows up in the terminal output.

Standard library only (no websocket package needed). Secrets never come in on
the command line: the cookie is read from a curl cookie jar file.

Usage: python3 -I wsprobe.py --url wss://localhost:8443/api/v1/clusters/<id>/shell \
         --origin https://localhost:8443 --cafile .dev/ca.pem --cookie-jar jar \
         --send 'kubectl get ns' --expect hub-workloads [--timeout 15]
Exit 0 when the text was seen; 1 otherwise (the reason goes to stderr).
"""

import argparse
import base64
import json
import os
import socket
import ssl
import struct
import sys
import time
import urllib.parse

OP_TEXT, OP_BINARY, OP_CLOSE, OP_PING, OP_PONG = 0x1, 0x2, 0x8, 0x9, 0xA


def read_cookie(jar_path, name):
    with open(jar_path, encoding="utf-8") as f:
        for line in f:
            line = line.rstrip("\n")
            if line.startswith("#HttpOnly_"):
                line = line[len("#HttpOnly_"):]
            elif line.startswith("#") or not line:
                continue
            fields = line.split("\t")
            if len(fields) == 7 and fields[5] == name:
                return fields[6]
    raise SystemExit(f"no {name} cookie in the cookie jar")


def send_frame(sock, opcode, payload):
    header = bytes([0x80 | opcode])
    n = len(payload)
    if n < 126:
        header += bytes([0x80 | n])
    elif n < 1 << 16:
        header += bytes([0x80 | 126]) + struct.pack("!H", n)
    else:
        header += bytes([0x80 | 127]) + struct.pack("!Q", n)
    mask = os.urandom(4)
    masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
    sock.sendall(header + mask + masked)


class Reader:
    def __init__(self, sock):
        self.sock = sock
        self.buf = b""

    def take(self, n):
        while len(self.buf) < n:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise ConnectionError("connection closed")
            self.buf += chunk
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def line(self):
        while b"\r\n" not in self.buf:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise ConnectionError("connection closed during the handshake")
            self.buf += chunk
        out, self.buf = self.buf.split(b"\r\n", 1)
        return out.decode("latin-1")

    def frame(self):
        b0, b1 = self.take(2)
        opcode, n = b0 & 0x0F, b1 & 0x7F
        if n == 126:
            (n,) = struct.unpack("!H", self.take(2))
        elif n == 127:
            (n,) = struct.unpack("!Q", self.take(8))
        mask = self.take(4) if b1 & 0x80 else None
        payload = self.take(n)
        if mask:
            payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
        return opcode, payload


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", required=True)
    ap.add_argument("--origin", required=True)
    ap.add_argument("--cafile", required=True)
    ap.add_argument("--cookie-jar", required=True)
    ap.add_argument("--send", required=True)
    ap.add_argument("--expect", required=True)
    ap.add_argument("--timeout", type=float, default=15)
    a = ap.parse_args()

    u = urllib.parse.urlsplit(a.url)
    if u.scheme != "wss":
        raise SystemExit("only wss:// URLs are allowed")
    host, port = u.hostname, u.port or 443
    cookie = read_cookie(a.cookie_jar, "hub_session")

    ctx = ssl.create_default_context(cafile=a.cafile)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.set_alpn_protocols(["http/1.1"])
    raw = socket.create_connection((host, port), timeout=a.timeout)
    sock = ctx.wrap_socket(raw, server_hostname=host)
    deadline = time.monotonic() + a.timeout

    key = base64.b64encode(os.urandom(16)).decode()
    path = u.path + (("?" + u.query) if u.query else "")
    req = (
        f"GET {path} HTTP/1.1\r\nHost: {u.netloc}\r\nUpgrade: websocket\r\n"
        f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n"
        f"Origin: {a.origin}\r\nCookie: hub_session={cookie}\r\n\r\n"
    )
    sock.sendall(req.encode())
    r = Reader(sock)
    status = r.line()
    while r.line():
        pass
    if " 101 " not in status + " ":
        print(f"wsprobe: upgrade refused: {status}", file=sys.stderr)
        return 1

    ready = False
    output = ""
    while time.monotonic() < deadline:
        sock.settimeout(max(0.1, deadline - time.monotonic()))
        try:
            opcode, payload = r.frame()
        except (socket.timeout, TimeoutError):
            break
        if opcode == OP_TEXT:
            msg = json.loads(payload)
            if msg.get("type") == "ready" and not ready:
                ready = True
                send_frame(sock, OP_TEXT, json.dumps({"type": "resize", "cols": 120, "rows": 40}).encode())
                send_frame(sock, OP_BINARY, (a.send + "\r").encode())
        elif opcode == OP_BINARY:
            output += payload.decode("utf-8", "replace")
            if ready and a.expect in output:
                send_frame(sock, OP_BINARY, b"exit\r")
                send_frame(sock, OP_CLOSE, struct.pack("!H", 1000))
                print(f"wsprobe: saw {a.expect!r} in the shell output")
                return 0
        elif opcode == OP_PING:
            send_frame(sock, OP_PONG, payload)
        elif opcode == OP_CLOSE:
            break
    print(f"wsprobe: did not see {a.expect!r} (ready={ready}); last output:\n{output[-800:]}", file=sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
