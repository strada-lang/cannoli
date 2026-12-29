#!/bin/bash
# TLS client certificates (ssl.verify_client): verification against a CA
# and a CRL, location rules (require_client_cert, client_cert_subject,
# client_cert_issuer), the $ssl_client_* variables, the $c methods, passing
# the certificate to a proxied backend, HTTP/2 and HTTP/3, verify_client =
# on, a SIGHUP that changes the CA, and configuration errors.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${BIN:-$ROOT/cannoli}"
H3PY="${H3PY:-python3}"
for tool in curl openssl python3; do command -v $tool >/dev/null || { echo "SKIP: $tool not installed"; exit 0; }; done
P=$(( 20000 + RANDOM % 12000 )); TP=$((P+1)); B=$((P+2)); F=$((P+3))
S="$(mktemp -d)"
stop() { for pid in $(ss -ltnpH "sport = :$1" 2>/dev/null | grep -o "pid=[0-9]*" | cut -d= -f2 | sort -u); do kill -9 "$pid" 2>/dev/null; done; }
stopu() { for pid in $(ss -lunpH "sport = :$1" 2>/dev/null | grep -o "pid=[0-9]*" | cut -d= -f2 | sort -u); do kill -9 "$pid" 2>/dev/null; done; }
cleanup() { stop $P; stop $TP; stopu $TP; stop $B; rm -rf "$S"; }
trap cleanup EXIT
FAILS=0
pass() { echo "  PASS: $*"; }
fail() { echo "  FAIL: $*"; FAILS=$((FAILS+1)); }
cd "$S" || exit 1

# a server certificate, a client CA with a CRL, client certificates, and a
# second CA nobody trusts
openssl req -x509 -newkey rsa:2048 -nodes -keyout srv.key -out srv.pem -days 1 -subj /CN=localhost -addext subjectAltName=DNS:localhost,IP:127.0.0.1 >/dev/null 2>&1
mkdir -p ca/newcerts; touch ca/index.txt; echo 1000 > ca/serial; echo 1000 > ca/crlnumber
cat > ca.cnf <<CNF
[ ca ]
default_ca = test
[ test ]
dir = $S/ca
database = \$dir/index.txt
new_certs_dir = \$dir/newcerts
serial = \$dir/serial
crlnumber = \$dir/crlnumber
certificate = $S/ca.pem
private_key = $S/ca.key
default_md = sha256
default_days = 1
default_crl_days = 1
policy = anything
[ anything ]
commonName = supplied
organizationName = optional
[ client ]
basicConstraints = CA:FALSE
extendedKeyUsage = clientAuth
CNF
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -days 2 -subj "/CN=Test Client CA" >/dev/null 2>&1
client() {  # name subject
  openssl req -newkey rsa:2048 -nodes -keyout "$1.key" -out "$1.csr" -subj "$2" >/dev/null 2>&1
  openssl ca -batch -config ca.cnf -extensions client -in "$1.csr" -out "$1.pem" >/dev/null 2>&1
}
client alice "/O=Eng/CN=alice"
client bob "/O=Sales/CN=bob"
client mallory "/O=Eng/CN=mallory"
openssl ca -batch -config ca.cnf -revoke mallory.pem >/dev/null 2>&1
openssl ca -batch -config ca.cnf -gencrl -out ca.crl >/dev/null 2>&1
openssl req -x509 -newkey rsa:2048 -nodes -keyout other.key -out other.pem -days 1 -subj "/O=Eng/CN=impostor" >/dev/null 2>&1
[ -s alice.pem ] && [ -s ca.crl ] || { echo "SKIP: openssl ca could not make the test certificates"; exit 0; }
dn() { openssl x509 -in "$1" -noout -subject -nameopt RFC2253 | sed 's/^subject=//'; }
ADN=$(dn alice.pem)

python3 - $B > backend.log 2>&1 <<'PY' &
import http.server, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        b = ("dn=%s cert=%s" % (self.headers.get("X-Client-DN", ""), "yes" if "BEGIN%20CERTIFICATE" in self.headers.get("X-Client-Cert", "") else "no")).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
disown
cat > app.strada <<'APP'
func cannoli_dispatch(scalar $c) str {
    $c->render_text("app verify=" . $c->client_cert_verify() . " subject=" . $c->client_cert_subject() . " serial=" . $c->client_cert_serial());
    return $c->done();
}
APP
H3=$(nm "$BIN" 2>/dev/null | grep -q ngtcp2_conn_server_new && "$H3PY" -I -c "import aioquic" 2>/dev/null && echo on || echo off)
write_conf() {  # mode ca [crl]
cat > c.conf <<CONF
[server]
host = 127.0.0.1
port = $P
workers = 2
http2 = on
http3 = $H3
[ssl]
enabled = 1
port = $TP
cert = $S/srv.pem
key = $S/srv.key
verify_client = $1
client_ca = $2
client_crl = ${3-$S/ca.crl}
[location /open/]
return = 200 verify=\$ssl_client_verify dn=\$ssl_client_s_dn issuer=\$ssl_client_i_dn
[location /need/]
require_client_cert = on
return = 200 need-ok
[location /eng/]
client_cert_subject = (^|,)O=Eng(,|\$)
return = 200 eng-ok
[location /issuer/]
client_cert_issuer = ^CN=Test Client CA\$
return = 200 issuer-ok
[location /app/]
library = $S/app.strada
[location /px/]
proxy_pass = http://127.0.0.1:$B/
proxy_set_header = X-Client-DN \$ssl_client_s_dn
proxy_set_header = X-Client-Cert \$ssl_client_escaped_cert
CONF
}
write_conf optional "$S/ca.pem"
"$BIN" -c c.conf > server.log 2>&1 &
MASTER=$!
disown
for _ in $(seq 1 80); do curl -s -o /dev/null "http://127.0.0.1:$P/open/" && break; sleep 0.1; done
sleep 0.3
T="https://127.0.0.1:$TP"
k() { curl -sk -m 5 "$@"; }
kc() { curl -sk -m 5 -o /dev/null -w '%{http_code}' "$@"; }
A="--cert $S/alice.pem --key $S/alice.key"

echo "verify_client = optional"
[ "$(k $T/open/)" = "verify=NONE dn= issuer=" ] && pass "no certificate: NONE" || fail "none: $(k $T/open/)"
[ "$(k $A $T/open/)" = "verify=SUCCESS dn=$ADN issuer=CN=Test Client CA" ] && pass "a valid certificate: SUCCESS, subject and issuer (RFC 2253)" || fail "alice: $(k $A $T/open/) / $(grep -i error server.log | tail -2)"
k --cert other.pem --key other.key $T/open/ | grep -q "^verify=FAILED:" && pass "a certificate from another CA: FAILED" || fail "other: $(k --cert other.pem --key other.key $T/open/)"
k --cert mallory.pem --key mallory.key $T/open/ | grep -q "^verify=FAILED:certificate revoked" && pass "a revoked certificate (CRL): FAILED:certificate revoked" || fail "revoked: $(k --cert mallory.pem --key mallory.key $T/open/)"
[ "$(kc $T/need/)" = 403 ] && [ "$(kc --cert other.pem --key other.key $T/need/)" = 403 ] && [ "$(k $A $T/need/)" = "need-ok" ] && pass "require_client_cert: only a verified certificate" || fail "need"
[ "$(k $A $T/eng/)" = "eng-ok" ] && [ "$(kc --cert bob.pem --key bob.key $T/eng/)" = 403 ] && [ "$(kc --cert other.pem --key other.key $T/eng/)" = 403 ] && pass "client_cert_subject (O=Eng; an untrusted O=Eng does not count)" || fail "subject"
[ "$(k --cert bob.pem --key bob.key $T/issuer/)" = "issuer-ok" ] && pass "client_cert_issuer" || fail "issuer: $(k --cert bob.pem --key bob.key $T/issuer/)"
k $A $T/app/ | grep -q "^app verify=SUCCESS subject=$ADN serial=[0-9A-F]\+" && pass "\$c->client_cert_verify(), _subject(), _serial()" || fail "app: $(k $A $T/app/)"
[ "$(k $A $T/px/)" = "dn=$ADN cert=yes" ] && pass "proxy_set_header with \$ssl_client_s_dn and \$ssl_client_escaped_cert" || fail "proxy: $(k $A $T/px/)"
# only a build with nghttp2 (and a curl that speaks HTTP/2) can answer over h2
if nm "$BIN" 2>/dev/null | grep -q nghttp2_session_server_new && curl --version | grep -q HTTP2; then
  [ "$(k --http2 $A -w ' %{http_version}' $T/need/)" = "need-ok 2" ] && pass "over HTTP/2" || fail "h2: $(k --http2 $A -w ' %{http_version}' $T/need/)"
else
  echo "  SKIP: over HTTP/2 (built without nghttp2)"
fi
[ "$(curl -s -m 5 http://127.0.0.1:$P/open/)" = "verify=NONE dn= issuer=" ] && [ "$(curl -s -m 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:$P/need/)" = 403 ] && pass "plain HTTP: no certificate" || fail "http"
if [ $H3 = on ]; then
  h3() { local path="${@: -1}"; rm -f "$S/0"; "$H3PY" -I "$ROOT/t/h3client.py" "${@:1:$#-1}" --out "$S" 127.0.0.1 $TP "$path" >/dev/null 2>&1; cat "$S/0" 2>/dev/null; }
  [ "$(h3 --cert alice.pem --key alice.key /open/)" = "verify=SUCCESS dn=$ADN issuer=CN=Test Client CA" ] && pass "over HTTP/3: a valid certificate" || fail "h3 alice: $(h3 --cert alice.pem --key alice.key /open/)"
  h3 --cert mallory.pem --key mallory.key /open/ | grep -q "^verify=FAILED:" && h3 /open/ | grep -q "^verify=NONE" && pass "over HTTP/3: revoked and missing" || fail "h3 revoked/none: $(h3 --cert mallory.pem --key mallory.key /open/) / $(h3 /open/)"
  [ "$(h3 --cert bob.pem --key bob.key /eng/ | head -c 60)" != "eng-ok" ] && [ "$(h3 --cert alice.pem --key alice.key /eng/)" = "eng-ok" ] && pass "over HTTP/3: location rules" || fail "h3 rules"
else
  echo "  (no HTTP/3 build or no aioquic: HTTP/3 not checked)"
fi

echo "SIGHUP with another CA"
write_conf optional "$S/other.pem" ""
kill -HUP $MASTER; sleep 1.5
k $A $T/open/ | grep -q "^verify=FAILED" && k --cert other.pem --key other.key $T/open/ | grep -q "^verify=SUCCESS" && pass "the new CA replaces the old one" || fail "reload CA: $(k $A $T/open/) / $(k --cert other.pem --key other.key $T/open/)"
stop $P; stop $TP; stopu $TP

echo "verify_client = on"
write_conf on "$S/ca.pem"
"$BIN" -c c.conf > server2.log 2>&1 &
disown
for _ in $(seq 1 80); do curl -s -o /dev/null "http://127.0.0.1:$P/open/" && break; sleep 0.1; done
[ "$(kc $T/open/)" = 400 ] && k $T/open/ | grep -q "No required SSL certificate" && [ "$(kc --cert other.pem --key other.key $T/open/)" = 400 ] && [ "$(k $A $T/open/ | cut -d' ' -f1)" = "verify=SUCCESS" ] \
  && pass "every HTTPS request needs a verified certificate (400 otherwise)" || fail "on: $(kc $T/open/) $(kc --cert other.pem --key other.key $T/open/)"
[ "$(curl -s -m 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:$P/open/)" = 200 ] && pass "plain HTTP is not affected" || fail "http with on"
stop $P; stop $TP; stopu $TP

echo "configuration errors"
bad() { printf '[server]\nport = %s\n%b\n' $P "$1" > bad.conf; OUT=$("$BIN" -t -c bad.conf 2>&1); echo "$OUT" | grep -q "$2" && pass "$3" || fail "$3: $OUT"; }
bad "[ssl]\nenabled = 1\ncert = $S/srv.pem\nkey = $S/srv.key\nverify_client = on" "needs ssl.client_ca" "verify_client without client_ca"
bad "[ssl]\nenabled = 1\ncert = $S/srv.pem\nkey = $S/srv.key\nverify_client = maybe\nclient_ca = $S/ca.pem" "off, optional or on" "verify_client's value is checked"
bad "[location /x/]\nrequire_client_cert = on\nreturn = 200 x" "need ssl.verify_client" "require_client_cert without verify_client"
! grep -q "exited, respawning" server.log server2.log && pass "no worker crashed" || fail "crash: $(grep -h -B2 'exited, respawning' server.log server2.log | head -5)"
[ $FAILS -eq 0 ] && echo "All client certificate tests passed!" || { echo "$FAILS failure(s)"; exit 1; }
