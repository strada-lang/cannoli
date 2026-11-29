#!/bin/bash
# HTTP/2: ALPN over TLS and h2c with prior knowledge, classic and loop
# workers; many streams on one connection, request bodies, large files,
# HEAD, streamed handler responses, the pipeline, refused upgrades, and
# HTTP/1.1 still working beside it. Skipped when the build has no nghttp2
# or curl cannot speak HTTP/2.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${BIN:-$ROOT/cannoli}"
for tool in curl openssl python3; do command -v $tool >/dev/null || { echo "SKIP: $tool not installed"; exit 0; }; done
curl --version | grep -q HTTP2 || { echo "SKIP: curl without HTTP/2"; exit 0; }
nm "$BIN" 2>/dev/null | grep -q nghttp2_session_server_new || { echo "SKIP: built without nghttp2"; exit 0; }
# four consecutive ports nobody is using (TCP), so a busy machine does not
# make a server fail to start
while :; do
  P=$(( 20000 + RANDOM % 15000 ))
  busy=0; for q in $P $((P+1)) $((P+2)) $((P+3)); do ss -ltnH "sport = :$q" 2>/dev/null | grep -q . && busy=1; done
  [ $busy = 0 ] && break
done
S="$(mktemp -d)"
stop() { for pid in $(ss -ltnpH "sport = :$1" 2>/dev/null | grep -o "pid=[0-9]*" | cut -d= -f2 | sort -u); do kill -9 "$pid" 2>/dev/null; done; }
cleanup() { for port in $P $((P+1)) $((P+2)) $((P+3)); do stop $port; done; rm -rf "$S"; }
trap cleanup EXIT
FAILS=0
pass() { echo "  PASS: $*"; }
fail() { echo "  FAIL: $*"; FAILS=$((FAILS+1)); }
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$S/k.pem" -out "$S/c.pem" -days 1 -subj /CN=localhost >/dev/null 2>&1
mkdir -p "$S/www"
head -c 5000000 /dev/urandom > "$S/www/big.bin"
cat > "$S/app.strada" <<'APP'
func cannoli_dispatch(scalar $c) str {
    my str $p = $c->path();
    if ($p eq "/n") { $c->render_text("n=" . $c->param("i")); return $c->done(); }
    if ($p eq "/post") { $c->render_text("got " . core::byte_length($c->body()) . " " . $c->header("X-T")); return $c->done(); }
    if ($p eq "/cookies") { $c->set_cookie("a", "1", "/"); $c->set_cookie("b", "2", "/"); $c->render_text("c"); return $c->done(); }
    if ($p eq "/stream") {
        $c->content_type("text/plain");
        $c->start_chunked();
        my int $i = 1;
        while ($i <= 3) { $c->write_chunk("part " . $i . "\n"); $i = $i + 1; }
        $c->end_chunked();
        return $c->done();
    }
    if ($p eq "/ws") { my scalar $ws = $c->ws_accept("", "*"); if (!defined($ws)) { $c->status(426); $c->render_text("no upgrade on h2"); return $c->done(); } return $c->done(); }
    return "";
}
APP

for mode in classic loop; do
  echo "$mode workers"
  HP=$([ $mode = classic ] && echo $P || echo $((P+2))); TP=$((HP+1))
  cat > "$S/$mode.conf" <<CONF
[server]
host = 127.0.0.1
port = $HP
workers = 2
loop_workers = $([ $mode = loop ] && echo 1 || echo 0)
http2 = on
http2_cleartext = on
[ssl]
enabled = 1
port = $TP
cert = $S/c.pem
key = $S/k.pem
[location /files/]
alias = $S/www/
[location /hdr]
add_header = X-Via edge
return = 200 edge
CONF
  "$BIN" -c "$S/$mode.conf" -l "$S/app.strada" > "$S/$mode.log" 2>&1 &
  disown
  for _ in $(seq 1 80); do curl -s -o /dev/null "http://127.0.0.1:$HP/n" && break; sleep 0.1; done
  curl -s -o /dev/null "http://127.0.0.1:$HP/n" || echo "  (the $mode server did not start: $(tail -5 "$S/$mode.log" | tr '\n' ' '))"
  T="https://127.0.0.1:$TP"
  [ "$(curl -sk -m 5 -o /dev/null -w '%{http_version}' "$T/n?i=1")" = 2 ] && pass "TLS: ALPN picks h2" || fail "TLS h2: $(curl -sk -m 5 -o /dev/null -w '%{http_version}' "$T/n?i=1")"
  [ "$(curl -s -m 5 --http2-prior-knowledge -w ' %{http_version}' "http://127.0.0.1:$HP/n?i=2")" = "n=2 2" ] && pass "h2c with prior knowledge" || fail "h2c"
  [ "$(curl -sk -m 5 --http1.1 -w ' %{http_version}' "$T/n?i=3")" = "n=3 1.1" ] && pass "HTTP/1.1 over TLS still works" || fail "http/1.1 tls"
  [ "$(curl -s -m 5 -w ' %{http_version}' "http://127.0.0.1:$HP/n?i=4")" = "n=4 1.1" ] && pass "HTTP/1.1 on the plain port still works" || fail "http/1.1 plain"
  # 50 requests multiplexed on one connection
  URLS=""; for i in $(seq 1 50); do URLS="$URLS $T/n?i=$i"; done
  OUT=$(curl -sk -m 20 --parallel --parallel-max 50 -w '\n%{http_version}\n' $URLS 2>/dev/null)
  GOT=$(echo "$OUT" | grep -o 'n=[0-9]*' | sort -u | wc -l)
  V2=$(echo "$OUT" | grep -cx 2)
  [ "$GOT" = 50 ] && [ "$V2" = 50 ] && pass "50 parallel requests over HTTP/2, each answered correctly" || fail "parallel: $GOT distinct answers, $V2 over h2"
  head -c 300000 /dev/urandom > "$S/blob"
  [ "$(curl -sk -m 10 -H 'X-T: v' --data-binary @"$S/blob" "$T/post")" = "got 300000 v" ] && pass "request body over h2 (300 KB)" || fail "post: $(curl -sk -m 10 --data-binary @"$S/blob" "$T/post")"
  [ "$(curl -sk -m 20 "$T/files/big.bin" | cmp - "$S/www/big.bin" && echo same)" = same ] && pass "5 MB file over h2" || fail "big file"
  [ "$(curl -sk -m 5 -r 100-199 "$T/files/big.bin" | cmp - <(tail -c +101 "$S/www/big.bin" | head -c 100) && echo same)" = same ] && pass "range over h2" || fail "range"
  H=$(curl -sk -m 5 -I "$T/files/big.bin" | tr -d '\r')
  echo "$H" | grep -q "^HTTP/2 200" && echo "$H" | grep -qi "^content-length: 5000000" && pass "HEAD" || fail "head: $(echo "$H" | head -3 | tr '\n' '|')"
  [ "$(curl -sk -m 5 -D - -o /dev/null "$T/cookies" | grep -ci '^set-cookie:')" = 2 ] && pass "two Set-Cookie headers" || fail "cookies"
  [ "$(curl -sk -m 5 "$T/stream")" = "$(printf 'part 1\npart 2\npart 3')" ] && pass "a handler's chunked stream arrives whole" || fail "stream: $(curl -sk -m 5 "$T/stream")"
  curl -sk -m 5 -D - -o /dev/null "$T/hdr" | tr -d '\r' | grep -q "^x-via: edge" && pass "the location pipeline applies" || fail "pipeline over h2"
  [ "$(curl -sk -m 5 -o /dev/null -w '%{http_code}' "$T/ws")" = 426 ] && pass "no WebSocket upgrade over h2" || fail "ws over h2: $(curl -sk -m 5 -o /dev/null -w '%{http_code}' "$T/ws")"
  ! grep -q "exited, respawning" "$S/$mode.log" && pass "no worker crashed" || fail "worker crash: $(grep -B2 'exited' "$S/$mode.log" | head -4)"
  stop $HP; stop $TP
done

echo "protocol abuse"
cat > "$S/abuse.conf" <<CONF
[server]
host = 127.0.0.1
port = $P
workers = 1
http2_cleartext = on
CONF
"$BIN" -c "$S/abuse.conf" --demo > "$S/abuse.log" 2>&1 &
disown
for _ in $(seq 1 80); do curl -s -o /dev/null "http://127.0.0.1:$P/hello" && break; sleep 0.1; done
R=$(python3 - $P <<'PY'
import socket, struct, sys, time
port = int(sys.argv[1])
def frame(t, flags, sid, payload=b""):
    return struct.pack(">I", len(payload))[1:] + bytes([t, flags]) + struct.pack(">I", sid) + payload
out = []
# 1. garbage after the preface: the server sends GOAWAY and closes
s = socket.create_connection(("127.0.0.1", port)); s.settimeout(3)
s.sendall(b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" + frame(4, 0, 0) + b"\xff" * 64)
data = b""
try:
    while True:
        d = s.recv(65536)
        if not d: break
        data += d
except Exception: pass
out.append("goaway" if b"\x07" in data[:200] or len(data) > 0 else "nothing")
# 2. rapid reset: many HEADERS + RST_STREAM pairs; the server must survive
s = socket.create_connection(("127.0.0.1", port)); s.settimeout(3)
hdr = bytes([0x82, 0x86, 0x84, 0x41, 0x09]) + b"localhost"   # GET, http, /, :authority localhost (HPACK)
buf = b"PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n" + frame(4, 0, 0)
for i in range(1, 2000, 2):
    buf += frame(1, 0x05, i, hdr) + frame(3, 0, i, struct.pack(">I", 8))
try:
    s.sendall(buf)
    time.sleep(0.5)
    s.recv(65536)
except Exception: pass
s.close()
print(" ".join(out))
PY
)
sleep 0.5
[ "$(curl -s -m 5 "http://127.0.0.1:$P/hello")" = "Hello, World!" ] && pass "malformed frames and a rapid-reset burst do not take the server down ($R)" || fail "server down after abuse: $(tail -3 "$S/abuse.log")"
stop $P

[ $FAILS -eq 0 ] && echo "All HTTP/2 tests passed!" || { echo "$FAILS failure(s)"; exit 1; }
