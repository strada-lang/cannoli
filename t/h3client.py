#!/usr/bin/env python3
"""Minimal HTTP/3 client for the tests (needs aioquic: pip install aioquic).

h3client.py [options] HOST PORT PATH [PATH...]
  -X METHOD        request method (default GET)
  -d FILE          request body from FILE
  -H 'Name: value' extra request header (repeatable)
  --authority A    :authority (default HOST:PORT)
  --out DIR        write each response body to DIR/<n>
  --cert F --key K a client certificate
All PATHs go over one QUIC connection, concurrently. One line per request
is printed: "<n> <status> <body length> <sha256 of body>", then the
headers of the first response as "h: name: value" lines.
"""
import argparse, asyncio, hashlib, os, ssl, sys
from aioquic.asyncio.client import connect
from aioquic.asyncio.protocol import QuicConnectionProtocol
from aioquic.h3.connection import H3_ALPN, H3Connection
from aioquic.h3.events import DataReceived, HeadersReceived
from aioquic.quic.configuration import QuicConfiguration


class Client(QuicConnectionProtocol):
    def __init__(self, *a, **k):
        super().__init__(*a, **k)
        self.h3 = H3Connection(self._quic)
        self.waiters = {}
        self.results = {}

    def quic_event_received(self, event):
        for ev in self.h3.handle_event(event):
            r = self.results.get(ev.stream_id)
            if r is None:
                continue
            if isinstance(ev, HeadersReceived):
                r["headers"] += ev.headers
            elif isinstance(ev, DataReceived):
                r["body"] += ev.data
            if getattr(ev, "stream_ended", False):
                w = self.waiters.pop(ev.stream_id, None)
                if w and not w.done():
                    w.set_result(r)

    async def request(self, method, authority, path, headers, body):
        sid = self._quic.get_next_available_stream_id()
        hdrs = [(b":method", method.encode()), (b":scheme", b"https"),
                (b":authority", authority.encode()), (b":path", path.encode())]
        hdrs += [(n.lower().encode(), v.encode()) for n, v in headers]
        self.results[sid] = {"headers": [], "body": b""}
        fut = asyncio.get_event_loop().create_future()
        self.waiters[sid] = fut
        self.h3.send_headers(sid, hdrs, end_stream=not body)
        if body:
            self.h3.send_data(sid, body, end_stream=True)
        self.transmit()
        return await asyncio.wait_for(fut, 20)


async def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("host"); ap.add_argument("port", type=int); ap.add_argument("paths", nargs="+")
    ap.add_argument("-X", default="GET"); ap.add_argument("-d"); ap.add_argument("-H", action="append", default=[])
    ap.add_argument("--authority"); ap.add_argument("--out"); ap.add_argument("--cafile")
    ap.add_argument("--cert"); ap.add_argument("--key")
    a = ap.parse_args()
    if a.X == "HEAD":
        # aioquic checks Content-Length against the body without knowing
        # the request was HEAD (where the length describes a GET)
        H3Connection._check_content_length = lambda self, stream: None
    cfg = QuicConfiguration(is_client=True, alpn_protocols=H3_ALPN)
    if a.cafile:
        cfg.load_verify_locations(a.cafile)
    else:
        cfg.verify_mode = ssl.CERT_NONE
    if a.cert:
        cfg.load_cert_chain(a.cert, a.key)     # a client certificate
    body = open(a.d, "rb").read() if a.d else b""
    headers = [tuple(x.strip() for x in h.split(":", 1)) for h in a.H]
    authority = a.authority or (f"[{a.host}]:{a.port}" if ":" in a.host else f"{a.host}:{a.port}")
    cfg.server_name = authority[1:authority.index("]")] if authority.startswith("[") else authority.rsplit(":", 1)[0]
    async with connect(a.host, a.port, configuration=cfg, create_protocol=Client) as c:
        res = await asyncio.gather(*[c.request(a.X, authority, p, headers, body) for p in a.paths])
    for n, r in enumerate(res):
        st = dict(r["headers"]).get(b":status", b"?").decode()
        print(n, st, len(r["body"]), hashlib.sha256(r["body"]).hexdigest())
        if a.out:
            open(os.path.join(a.out, str(n)), "wb").write(r["body"])
    for k, v in res[0]["headers"]:
        print("h: %s: %s" % (k.decode(), v.decode()))

try:
    asyncio.run(main())
except Exception as e:
    print("ERROR", type(e).__name__, e)
    sys.exit(1)
