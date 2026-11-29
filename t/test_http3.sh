#!/bin/bash
# HTTP/3 over QUIC: requests, many streams on one connection, request
# bodies, large files, ranges, HEAD, streamed handler responses, the
# location pipeline, Alt-Svc on HTTPS, HTTP/1.1 and HTTPS beside it, a
# SIGHUP reload, and garbage datagrams. Skipped when the build has no
# HTTP/3 (make quic-deps) or python3's aioquic is missing (H3PY=python
# with aioquic, e.g. a venv).
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${BIN:-$ROOT/cannoli}"
H3PY="${H3PY:-python3}"
for tool in curl openssl python3; do command -v $tool >/dev/null || { echo "SKIP: $tool not installed"; exit 0; }; done
nm "$BIN" 2>/dev/null | grep -q ngtcp2_conn_server_new || { echo "SKIP: built without HTTP/3"; exit 0; }
"$H3PY" -I -c "import aioquic" 2>/dev/null || { echo "SKIP: aioquic not installed (pip install aioquic; H3PY=/path/to/python)"; exit 0; }
P=$(( 20000 + RANDOM % 15000 )); TP=$((P+1))
S="$(mktemp -d)"
stop() { for pid in $(ss -ltnpH "sport = :$1" 2>/dev/null | grep -o "pid=[0-9]*" | cut -d= -f2 | sort -u); do kill -9 "$pid" 2>/dev/null; done; }
stopu() { for pid in $(ss -lunpH "sport = :$1" 2>/dev/null | grep -o "pid=[0-9]*" | cut -d= -f2 | sort -u); do kill -9 "$pid" 2>/dev/null; done; }
cleanup() { stop $P; stop $TP; stopu $TP; stop $((P+3)); rm -rf "$S"; }
trap cleanup EXIT
FAILS=0
pass() { echo "  PASS: $*"; }
fail() { echo "  FAIL: $*"; FAILS=$((FAILS+1)); }
h3() { "$H3PY" -I "$ROOT/t/h3client.py" "$@" 2>&1; }
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$S/k.pem" -out "$S/c.pem" -days 1 -subj /CN=localhost -addext subjectAltName=DNS:localhost,IP:127.0.0.1 >/dev/null 2>&1
# a vhost with a certificate of its own, from a test CA
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$S/ca.key" -out "$S/ca.pem" -days 1 -subj /CN=TestCA >/dev/null 2>&1
openssl req -newkey rsa:2048 -nodes -keyout "$S/alpha.key" -out "$S/alpha.csr" -subj /CN=alpha >/dev/null 2>&1
printf 'subjectAltName=DNS:alpha.test\n' > "$S/alpha.ext"
openssl x509 -req -in "$S/alpha.csr" -CA "$S/ca.pem" -CAkey "$S/ca.key" -CAcreateserial -out "$S/alpha.pem" -days 1 -extfile "$S/alpha.ext" >/dev/null 2>&1
mkdir -p "$S/www" "$S/out"
head -c 5000000 /dev/urandom > "$S/www/big.bin"
cat > "$S/app.strada" <<'APP'
func cannoli_dispatch(scalar $c) str {
    my str $p = $c->path();
    if ($p eq "/n") { $c->render_text("n=" . $c->param("i")); return $c->done(); }
    if ($p eq "/post") { $c->render_text("got " . core::byte_length($c->body()) . " " . $c->header("X-T")); return $c->done(); }
    if ($p eq "/ver") { $c->render_text($c->header("Host")); return $c->done(); }
    if ($p eq "/stream") {
        $c->content_type("text/plain");
        $c->start_chunked();
        my int $i = 1;
        while ($i <= 3) { $c->write_chunk("part " . $i . "\n"); $i = $i + 1; }
        $c->end_chunked();
        return $c->done();
    }
    if ($p eq "/boom") { die("boom"); }
    if ($p eq "/cookie") { $c->render_text($c->header("Cookie")); return $c->done(); }
    return "";
}
APP
cat > "$S/h3.conf" <<CONF
[server]
host = 127.0.0.1
port = $P
workers = 2
http2 = on
http3 = on
http3_workers = 2
[ssl]
enabled = 1
port = $TP
cert = $S/c.pem
key = $S/k.pem
[log]
access_file = $S/access.log
[location /files/]
alias = $S/www/
[location /hdr]
add_header = X-Via edge
return = 200 edge
[location /slow]
proxy_pass = http://127.0.0.1:$((P+3))
[location /up/]
proxy_pass = http://127.0.0.1:$((P+3))
[vhost alpha.test]
cert = $S/alpha.pem
key = $S/alpha.key
return = 200 alpha
CONF
# a slow upstream, for a request that is in flight across a reload
python3 - $((P+3)) > /dev/null 2>&1 <<'PY' &
import http.server, sys, time
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def do_GET(self):
        if self.path == "/up/big":
            b = bytes(range(256)) * 12288          # 3 MB
            self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
            return
        if self.path == "/up/chunked":
            self.send_response(200); self.send_header("Transfer-Encoding", "chunked"); self.end_headers()
            for i in range(200):
                d = (b"chunk %d\n" % i) * 100
                self.wfile.write(b"%x\r\n%s\r\n" % (len(d), d))
            self.wfile.write(b"0\r\n\r\n")
            return
        time.sleep(1.5)
        b = b"slow done"
        self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
disown
"$BIN" -c "$S/h3.conf" -l "$S/app.strada" > "$S/server.log" 2>&1 &
MASTER=$!
disown
for _ in $(seq 1 80); do curl -s -o /dev/null "http://127.0.0.1:$P/n" && break; sleep 0.1; done
grep -q "HTTP/3 listening" "$S/server.log" || fail "no HTTP/3 listener: $(tail -5 "$S/server.log")"
sleep 0.3

sha() { sha256sum "$1" | cut -d' ' -f1; }
R=$(h3 127.0.0.1 $TP "/n?i=1" --out "$S/out")
[ "$(echo "$R" | head -1 | cut -d' ' -f2)" = 200 ] && [ "$(cat "$S/out/0")" = "n=1" ] && pass "a request over HTTP/3" || fail "h3 request: $R / $(tail -5 "$S/server.log")"
echo "$R" | grep -qi "^h: content-type: text/plain" && pass "response headers arrive" || fail "headers: $(echo "$R" | grep '^h:' | head -5)"
R=$(h3 --cafile "$S/c.pem" --authority localhost:$TP 127.0.0.1 $TP /ver --out "$S/out")
[ "$(echo "$R" | head -1 | cut -d' ' -f2)" = 200 ] && [ "$(cat "$S/out/0")" = "localhost:$TP" ] && pass "certificate verifies; :authority becomes Host" || fail "verify/authority: $R"
PATHS=""; for i in $(seq 1 50); do PATHS="$PATHS /n?i=$i"; done
R=$(h3 127.0.0.1 $TP $PATHS --out "$S/out")
OK=0; for i in $(seq 1 50); do [ "$(cat "$S/out/$((i-1))" 2>/dev/null)" = "n=$i" ] && OK=$((OK+1)); done
[ $OK = 50 ] && pass "50 concurrent streams on one connection, each answered correctly" || fail "parallel: $OK/50 ($(echo "$R" | head -2))"
head -c 300000 /dev/urandom > "$S/blob"
R=$(h3 -X POST -d "$S/blob" -H "X-T: v" 127.0.0.1 $TP /post --out "$S/out")
[ "$(cat "$S/out/0")" = "got 300000 v" ] && pass "request body (300 KB)" || fail "post: $R $(cat "$S/out/0")"
R=$(h3 127.0.0.1 $TP /files/big.bin --out "$S/out")
[ "$(sha "$S/out/0")" = "$(sha "$S/www/big.bin")" ] && pass "5 MB file intact" || fail "big file: $R"
R=$(h3 -H "Range: bytes=100-199" 127.0.0.1 $TP /files/big.bin --out "$S/out")
[ "$(echo "$R" | head -1 | cut -d' ' -f2)" = 206 ] && cmp -s "$S/out/0" <(tail -c +101 "$S/www/big.bin" | head -c 100) && pass "byte range" || fail "range: $R"
R=$(h3 -X HEAD 127.0.0.1 $TP /files/big.bin)
echo "$R" | head -1 | grep -q "^0 200 0 " && echo "$R" | grep -qi "^h: content-length: 5000000" && pass "HEAD: length, no body" || fail "head: $R"
R=$(h3 127.0.0.1 $TP /stream --out "$S/out")
[ "$(cat "$S/out/0")" = "$(printf 'part 1\npart 2\npart 3')" ] && pass "a handler's chunked stream arrives whole" || fail "stream: $R"
R=$(h3 127.0.0.1 $TP /hdr)
echo "$R" | grep -qi "^h: x-via: edge" && pass "the location pipeline applies" || fail "pipeline: $R"
R=$(h3 -H "Cookie: a=1" -H "Cookie: b=2" 127.0.0.1 $TP /cookie --out "$S/out")
[ "$(cat "$S/out/0")" = "a=1; b=2" ] && pass "split cookie fields arrive as one Cookie header" || fail "cookies: $(cat "$S/out/0")"
R=$(h3 -H "Host: evil.test" 127.0.0.1 $TP /ver --out "$S/out")
[ "$(cat "$S/out/0")" = "127.0.0.1:$TP" ] && pass ":authority wins over a Host header" || fail "host: $(cat "$S/out/0")"
R=$(h3 --cafile "$S/ca.pem" --authority alpha.test:$TP 127.0.0.1 $TP / --out "$S/out")
[ "$(cat "$S/out/0")" = "alpha" ] && pass "a vhost's own certificate (SNI) verifies over QUIC" || fail "vhost cert over h3: $R"
R=$(h3 127.0.0.1 $TP /up/big --out "$S/out")
[ "$(sha "$S/out/0")" = "$(python3 -c 'import hashlib; print(hashlib.sha256(bytes(range(256)) * 12288).hexdigest())')" ] && pass "a 3 MB proxied response arrives whole" || fail "proxied big: $R"
R=$(h3 127.0.0.1 $TP /up/chunked --out "$S/out")
[ "$(sha "$S/out/0")" = "$(python3 -c 'import hashlib; print(hashlib.sha256(b"".join((b"chunk %d\n" % i) * 100 for i in range(200))).hexdigest())')" ] && pass "a chunked upstream response arrives whole" || fail "proxied chunked: $R"
R=$(h3 127.0.0.1 $TP /boom)
[ "$(echo "$R" | head -1 | cut -d' ' -f2)" = 500 ] && pass "a handler that dies gets a 500" || fail "die: $R"
[ "$(h3 127.0.0.1 $TP /nope | head -1 | cut -d' ' -f2)" = 404 ] && pass "404 for unknown paths" || fail "404"
grep -q '"GET /n HTTP/3" 200' "$S/access.log" && pass "the access log records HTTP/3" || fail "access log: $(head -2 "$S/access.log")"
curl -sk -m 5 -D - -o /dev/null "https://127.0.0.1:$TP/n?i=1" | tr -d '\r' | grep -qi "^alt-svc: h3=\":$TP\"" && pass "HTTPS responses advertise Alt-Svc" || fail "alt-svc: $(curl -sk -m 5 -D - -o /dev/null "https://127.0.0.1:$TP/n")"
[ "$(curl -sk -m 5 -w ' %{http_version}' "https://127.0.0.1:$TP/n?i=7")" = "n=7 2" ] && pass "HTTP/2 over TCP still works" || fail "h2 beside h3"
[ "$(curl -s -m 5 "http://127.0.0.1:$P/n?i=8")" = "n=8" ] && pass "plain HTTP still works" || fail "http beside h3"

# a browser: Chrome forced onto QUIC (BoringSSL is stricter than aioquic
# about the handshake: session tickets, for one). The access log shows the
# protocol it used.
CHROME=$(command -v google-chrome || command -v chromium || command -v chromium-browser)
if [ -n "$CHROME" ]; then
  SPKI=$(openssl x509 -in "$S/c.pem" -pubkey -noout | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | base64)
  python3 -c "print('<p id=x>' + 'quic ' * 200000 + '</p>')" > "$S/www/page.html"
  timeout 60 "$CHROME" --headless=new --no-sandbox --disable-gpu --user-data-dir="$S/chrome" --enable-quic \
    --origin-to-force-quic-on=localhost:$TP --host-resolver-rules="MAP localhost 127.0.0.1" \
    --ignore-certificate-errors-spki-list="$SPKI" --dump-dom "https://localhost:$TP/files/page.html" > "$S/dom" 2>/dev/null
  [ "$(grep -o 'quic' "$S/dom" | wc -l)" = 200000 ] && grep -q '"GET /files/page.html HTTP/3" 200' "$S/access.log" \
    && pass "Chrome loads a 1 MB page over HTTP/3" || fail "chrome: $(wc -c < "$S/dom") bytes of DOM; $(grep 'page.html' "$S/access.log" | tail -2)"
else
  echo "  (no Chrome: browser interop not checked)"
fi

# garbage and truncated datagrams must not hurt the QUIC processes
python3 - $TP <<'PY'
import os, socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
for n in range(2000):
    d = os.urandom(n % 1400 + 1)
    if n % 3 == 0: d = b"\xc0\x00\x00\x00\x01" + d          # long header, v1
    if n % 7 == 0: d = b"\xc0\x0a\x0a\x0a\x0a" + d          # unknown version
    s.sendto(d, ("127.0.0.1", int(sys.argv[1])))
PY
sleep 0.5
R=$(h3 127.0.0.1 $TP "/n?i=9" --out "$S/out")
[ "$(cat "$S/out/0")" = "n=9" ] && pass "garbage datagrams do not take HTTP/3 down" || fail "after garbage: $R"

# SIGHUP: a request in flight finishes on the old generation, and a fresh
# generation serves new connections
h3 127.0.0.1 $TP /slow --out "$S/out" > "$S/slow.txt" &
SLOW=$!
sleep 0.4
kill -HUP "$MASTER"
sleep 0.3
R=$(h3 127.0.0.1 $TP "/n?i=11")
[ "$(echo "$R" | head -1 | cut -d' ' -f2)" = 200 ] && pass "a new connection is served while the old generation drains" || fail "during drain: $R"
wait $SLOW
[ "$(head -1 "$S/slow.txt" | cut -d' ' -f2)" = 200 ] && [ "$(cat "$S/out/0")" = "slow done" ] && pass "a request in flight across SIGHUP completes" || fail "slow across HUP: $(cat "$S/slow.txt")"
sleep 1
R=$(h3 127.0.0.1 $TP "/n?i=10" --out "$S/out")
[ "$(cat "$S/out/0")" = "n=10" ] && pass "HTTP/3 after a SIGHUP reload" || fail "after HUP: $R / $(tail -5 "$S/server.log")"
[ "$(pgrep -P "$MASTER" -f 'cannoli \[quic\]' | wc -l)" = 2 ] && pass "two QUIC processes after the reload" || fail "quic processes: $(pgrep -af 'cannoli \[quic\]')"
! grep -q "exited, respawning" "$S/server.log" && pass "no process crashed" || fail "crash: $(grep -B3 'exited, respawning' "$S/server.log" | head -8)"
stop $P; stop $TP; stopu $TP

# dual stack: bound to ::, clients over IPv4 and IPv6
if ip -6 addr show lo 2>/dev/null | grep -q "::1"; then
  sed -e "s/^host = 127.0.0.1/host = ::/" "$S/h3.conf" > "$S/ds.conf"
  "$BIN" -c "$S/ds.conf" -l "$S/app.strada" > "$S/ds.log" 2>&1 &
  disown
  for _ in $(seq 1 80); do curl -s -o /dev/null "http://127.0.0.1:$P/n" && break; sleep 0.1; done
  sleep 0.3
  R4=$(h3 127.0.0.1 $TP "/n?i=4" --out "$S/out"); B4=$(cat "$S/out/0" 2>/dev/null)
  R6=$(h3 ::1 $TP "/n?i=6" --out "$S/out"); B6=$(cat "$S/out/0" 2>/dev/null)
  [ "$B4" = "n=4" ] && [ "$B6" = "n=6" ] && pass "bound to ::, served over IPv4 and IPv6" || fail "dual stack: v4 '$R4' v6 '$R6'"
  stop $P; stop $TP; stopu $TP
fi

[ $FAILS -eq 0 ] && echo "All HTTP/3 tests passed!" || { echo "$FAILS failure(s)"; exit 1; }
