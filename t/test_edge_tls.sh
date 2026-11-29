#!/bin/bash
# Per-vhost TLS certificates (SNI), OCSP stapling, brotli and gzip on the
# fly (static files and "compress = on" locations) and sendfile(2).
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${BIN:-$ROOT/cannoli}"
for tool in curl python3 openssl; do command -v $tool >/dev/null || { echo "SKIP: $tool not installed"; exit 0; }; done
P=$(( 20000 + RANDOM % 15000 ))
S="$(mktemp -d)"
stop() { for pid in $(ss -ltnpH "sport = :$1" 2>/dev/null | grep -o "pid=[0-9]*" | cut -d= -f2 | sort -u); do kill -9 "$pid" 2>/dev/null; done; }
cleanup() { for port in $P $((P+1)) $((P+2)); do stop $port; done; rm -rf "$S"; }
trap cleanup EXIT
FAILS=0
pass() { echo "  PASS: $*"; }
fail() { echo "  FAIL: $*"; FAILS=$((FAILS+1)); }
cd "$S" || exit 1

# a CA, three leaf certificates, and an OCSP response for one of them
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -days 2 -subj /CN=TestCA >/dev/null 2>&1
leaf() {
  openssl req -newkey rsa:2048 -nodes -keyout "$1.key" -out "$1.csr" -subj "/CN=$1" >/dev/null 2>&1
  printf 'subjectAltName=DNS:%s\n' "$2" > "$1.ext"
  openssl x509 -req -in "$1.csr" -CA ca.pem -CAkey ca.key -CAcreateserial -out "$1.pem" -days 2 -extfile "$1.ext" >/dev/null 2>&1
}
leaf default localhost
leaf alpha alpha.test
leaf beta "*.beta.test"
touch index.txt
openssl ocsp -issuer ca.pem -cert alpha.pem -reqout req.der >/dev/null 2>&1
openssl ocsp -index index.txt -rsigner ca.pem -rkey ca.key -CA ca.pem -reqin req.der -respout alpha.ocsp -ndays 1 >/dev/null 2>&1
[ -s alpha.ocsp ] || echo "  (no OCSP response could be made: stapling not checked)"

mkdir -p www
python3 -c "print('<p>' + 'compressible text ' * 4000 + '</p>')" > www/page.html
head -c 3000000 /dev/urandom > www/big.bin
cat > app.strada <<'APP'
func cannoli_dispatch(scalar $c) str {
    if ($c->path() eq "/dyn/text") { $c->render_text("dynamic " x 2000); return $c->done(); }
    return "";
}
APP

cat > tls.conf <<CONF
[server]
host = 127.0.0.1
port = $P
workers = 1
http2 = on
[ssl]
enabled = 1
port = $((P+1))
cert = $S/default.pem
key = $S/default.key

[vhost alpha.test]
cert = $S/alpha.pem
key = $S/alpha.key
ocsp_response = $S/alpha.ocsp
return = 200 alpha

[vhost *.beta.test]
cert = $S/beta.pem
key = $S/beta.key
return = 200 beta

[location /files/]
alias = $S/www/

[location /dyn/]
compress = on
library = $S/app.strada
CONF
[ -s alpha.ocsp ] || sed -i '/ocsp_response/d' tls.conf
"$BIN" -c tls.conf > server.log 2>&1 &
disown
for _ in $(seq 1 80); do curl -s -o /dev/null "http://127.0.0.1:$P/files/page.html" && break; sleep 0.1; done

echo "SNI"
cn() { echo | openssl s_client -connect 127.0.0.1:$((P+1)) -servername "$1" 2>/dev/null | openssl x509 -noout -subject 2>/dev/null | sed 's/.*CN *= *//'; }
[ "$(cn alpha.test)" = "alpha" ] && pass "alpha.test gets its own certificate" || fail "alpha cert: $(cn alpha.test) / $(tail -3 server.log)"
[ "$(cn www.beta.test)" = "beta" ] && pass "a wildcard vhost name selects its certificate" || fail "beta cert: $(cn www.beta.test)"
[ "$(cn unknown.test)" = "default" ] && pass "other names get the listener's certificate" || fail "default cert: $(cn unknown.test)"
[ "$(curl -s -m 5 --cacert ca.pem --resolve alpha.test:$((P+1)):127.0.0.1 https://alpha.test:$((P+1))/)" = "alpha" ] && pass "HTTPS request verified against the CA and routed to the vhost" || fail "https alpha"
if nm -D "$BIN" 2>/dev/null | grep -q nghttp2_session_server_new || nm "$BIN" 2>/dev/null | grep -q nghttp2_session_server_new; then
  [ "$(curl -s -m 5 --http2 --cacert ca.pem --resolve alpha.test:$((P+1)):127.0.0.1 -w ' %{http_version}' https://alpha.test:$((P+1))/)" = "alpha 2" ] && pass "HTTP/2 on a vhost's own certificate" || fail "h2 on vhost cert: $(curl -s -m 5 --http2 --cacert ca.pem --resolve alpha.test:$((P+1)):127.0.0.1 -w ' %{http_version}' https://alpha.test:$((P+1))/)"
fi

echo "OCSP stapling"
if [ -s alpha.ocsp ]; then
  OUT=$(echo | openssl s_client -connect 127.0.0.1:$((P+1)) -servername alpha.test -status 2>/dev/null)
  echo "$OUT" | grep -q "OCSP Response Status: successful" && pass "stapled OCSP response for alpha.test" || fail "no staple: $(echo "$OUT" | grep -i ocsp | head -2)"
  OUT=$(echo | openssl s_client -connect 127.0.0.1:$((P+1)) -servername www.beta.test -status 2>/dev/null)
  echo "$OUT" | grep -q "OCSP response: no response sent" && pass "no staple where none is configured" || fail "beta staple: $(echo "$OUT" | grep -i ocsp | head -2)"
else
  echo "  SKIP: openssl could not make an OCSP response"
fi

echo "compression"
H=$(curl -s -m 5 -H 'Accept-Encoding: br' -D - -o body.br "http://127.0.0.1:$P/files/page.html" | tr -d '\r')
if nm -D "$BIN" 2>/dev/null | grep -q BrotliEncoderCompress; then
  echo "$H" | grep -qi "^content-encoding: br" && pass "static file compressed with brotli on the fly" || fail "br: $(echo "$H" | grep -i encoding)"
  python3 -c "
import sys
try:
    import brotli
except ImportError:
    sys.exit(2)
sys.exit(0 if brotli.decompress(open('body.br','rb').read()) == open('www/page.html','rb').read() else 1)"
  case $? in 0) pass "brotli body decodes to the file";; 2) echo "  (python brotli module missing: body not decoded)";; *) fail "brotli body differs";; esac
else
  echo "  SKIP: built without libbrotlienc"
fi
[ "$(curl -s -m 5 --compressed -H 'Accept-Encoding: gzip' "http://127.0.0.1:$P/files/page.html" | cmp - www/page.html && echo same)" = "same" ] \
  && curl -s -m 5 -H 'Accept-Encoding: gzip' -D - -o /dev/null "http://127.0.0.1:$P/files/page.html" | tr -d '\r' | grep -qi "^content-encoding: gzip" \
  && pass "gzip when brotli is not accepted" || fail "gzip static"
H=$(curl -s -m 5 -H 'Accept-Encoding: gzip' -D - -o dyn.gz "http://127.0.0.1:$P/dyn/text" | tr -d '\r')
echo "$H" | grep -qi "^content-encoding: gzip" && [ "$(gunzip -c dyn.gz | wc -c)" = 16000 ] && pass "compress = on compresses an application's response" || fail "compress on: $(echo "$H" | grep -i encoding)"
[ "$(curl -s -m 5 -D - -o /dev/null "http://127.0.0.1:$P/dyn/text" | tr -d '\r' | grep -ci '^content-encoding')" = 0 ] && pass "nothing compressed for a client that does not ask" || fail "compressed without Accept-Encoding"

echo "sendfile"
[ "$(curl -s -m 10 "http://127.0.0.1:$P/files/big.bin" | cmp - www/big.bin && echo same)" = "same" ] && pass "3 MB file over HTTP intact" || fail "big file over HTTP"
[ "$(curl -s -m 10 -r 1000-1999 "http://127.0.0.1:$P/files/big.bin" | cmp - <(tail -c +1001 www/big.bin | head -c 1000) && echo same)" = "same" ] && pass "byte range served" || fail "range"
if command -v strace >/dev/null; then
  # a second server started under strace: does serving the file call sendfile?
  printf '[server]\nhost = 127.0.0.1\nport = %s\nworkers = 1\n[location /files/]\nalias = %s/www/\n' $((P+2)) "$S" > sf.conf
  strace -f -qq -e trace=sendfile -o strace.out "$BIN" -c sf.conf > sf.log 2>&1 &
  disown
  for _ in $(seq 1 80); do curl -s -o /dev/null "http://127.0.0.1:$((P+2))/files/page.html" && break; sleep 0.1; done
  curl -s -m 10 -o /dev/null "http://127.0.0.1:$((P+2))/files/big.bin"
  stop $((P+2)); sleep 0.3
  if [ -s strace.out ] || grep -q "sendfile" strace.out 2>/dev/null; then
    grep -q "sendfile(" strace.out && pass "the worker used sendfile(2)" || fail "no sendfile call seen"
  else
    echo "  (strace produced nothing here: sendfile use not observed)"
  fi
fi

[ $FAILS -eq 0 ] && echo "All edge TLS tests passed!" || { echo "$FAILS failure(s)"; exit 1; }
