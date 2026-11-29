#!/usr/bin/env python3
"""Backends for t/test_location_directives.sh.

directive_backends.py HTTP_PORT FCGI_PORT

HTTP (threaded, HTTP/1.1):
  /echo...        the request line and headers, one per line
  /hdrs           a response with X-Secret and X-Keep
  /slow           answers after 3 s
  /count...       "n=<times this path (without query) was fetched>"; ?slow=1 waits 1.5 s
  /status/NNN     answers with that status (and a counter)
  /toggle/...     200 "fresh <n>" until /set500 is fetched, then 500
  websocket       an Upgrade request gets 101 (then the connection closes)
FastCGI (one request per connection): the parameters, sorted, as
"NAME=value" lines; SCRIPT_NAME containing "slow" waits 3 s.
"""
import socket, struct, sys, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

counts = {}
lock = threading.Lock()
state = {"fail": False}

def bump(key):
    with lock:
        counts[key] = counts.get(key, 0) + 1
        return counts[key]

class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def send(self, code, body, headers=()):
        b = body.encode() if isinstance(body, str) else body
        self.send_response(code)
        for k, v in headers: self.send_header(k, v)
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        if self.command != "HEAD": self.wfile.write(b)
    def do_GET(self):
        p = self.path
        base = p.split("?")[0]
        if self.headers.get("Upgrade", "").lower() == "websocket":
            self.send_response(101); self.send_header("Upgrade", "websocket"); self.send_header("Connection", "Upgrade"); self.end_headers()
            self.close_connection = True
            return
        if base.startswith("/echo"):
            lines = [self.requestline] + ["%s: %s" % (k.lower(), v) for k, v in self.headers.items()]
            return self.send(200, "\n".join(lines) + "\n")
        if base == "/hdrs":
            return self.send(200, "hdrs", [("X-Secret", "s3cret"), ("X-Keep", "kept")])
        if base == "/empty":
            return self.send(200, "", [("X-Empty", "yes")])
        if base == "/nocontent":
            self.send_response(204); self.send_header("X-Empty", "204"); self.end_headers(); return
        if base == "/slow":
            time.sleep(3); return self.send(200, "slow")
        if base == "/set500":
            state["fail"] = True; return self.send(200, "set")
        if base.startswith("/toggle"):
            if state["fail"]: return self.send(500, "broken")
            return self.send(200, "fresh %d" % bump(base))
        if base.startswith("/status/"):
            code = int(base.split("/")[2])
            return self.send(code, "status %d n=%d" % (code, bump(base)))
        if base.startswith("/count"):
            if "slow=1" in p: time.sleep(1.5)
            return self.send(200, "n=%d" % bump(base))
        return self.send(404, "nope")
    do_HEAD = do_GET
    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        data = self.rfile.read(n)
        return self.send(200, "posted %d" % len(data))

def fcgi_serve(port):
    ls = socket.socket(); ls.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    ls.bind(("127.0.0.1", port)); ls.listen(64)
    def one(c):
        buf = b""; params = b""; done = False; rid = 1
        try:
            while not done:
                d = c.recv(65536)
                if not d: return
                buf += d
                while len(buf) >= 8:
                    _, t, rid, clen, plen, _ = struct.unpack(">BBHHBB", buf[:8])
                    if len(buf) < 8 + clen + plen: break
                    content = buf[8:8 + clen]; buf = buf[8 + clen + plen:]
                    if t == 4: params += content
                    if t == 5 and clen == 0: done = True
            pv = {}; i = 0
            def ln(i):
                b = params[i]
                if b < 128: return b, i + 1
                return struct.unpack(">I", params[i:i + 4])[0] & 0x7fffffff, i + 4
            while i < len(params):
                nl, i = ln(i); vl, i = ln(i)
                pv[params[i:i + nl].decode()] = params[i + nl:i + nl + vl].decode(); i += nl + vl
            if "slow" in pv.get("SCRIPT_NAME", ""): time.sleep(3)
            out = b"Content-Type: text/plain\r\n\r\n" + "".join("%s=%s\n" % kv for kv in sorted(pv.items())).encode()
            rec = lambda t, b: struct.pack(">BBHHBB", 1, t, rid, len(b), 0, 0) + b
            c.sendall(rec(6, out) + rec(6, b"") + rec(3, struct.pack(">IB3x", 0, 0)))
        except Exception:
            pass
        finally:
            c.close()
    while True:
        c, _ = ls.accept()
        threading.Thread(target=one, args=(c,), daemon=True).start()

threading.Thread(target=fcgi_serve, args=(int(sys.argv[2]),), daemon=True).start()
ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
