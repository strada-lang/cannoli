#!/bin/bash
# The configurable pipeline (src/edge.strada, src/proxy.strada): locations,
# vhosts, access rules, basic auth, request rate limits, rewrites and
# returns, try_files, add_header, map/geo, the access-log format, HTTP and
# FastCGI proxying with upstream pools, failover and health checks,
# WebSocket proxying, the cache and the TCP stream proxy. The upstreams are
# Cannoli instances running a small interpreted application.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${BIN:-$ROOT/cannoli}"
for tool in curl python3; do command -v $tool >/dev/null || { echo "SKIP: $tool not installed"; exit 0; }; done
P=$(( 20000 + RANDOM % 12000 ))
S="$(mktemp -d)"
stop() { for pid in $(ss -ltnpH "sport = :$1" 2>/dev/null | grep -o "pid=[0-9]*" | cut -d= -f2 | sort -u); do kill -9 "$pid" 2>/dev/null; done; }
cleanup() { for port in $(seq $P $((P + 14))); do stop $port; done; [ -n "$HPID" ] && kill $HPID 2>/dev/null; [ -n "$UPID" ] && kill $UPID 2>/dev/null; rm -rf "$S"; }
HPID=""; UPID=""
trap cleanup EXIT
trap "" PIPE
FAILS=0
pass() { echo "  PASS: $*"; }
fail() { echo "  FAIL: $*"; FAILS=$((FAILS+1)); }
up() { for _ in $(seq 1 100); do curl -s -o /dev/null "http://127.0.0.1:$1$2" && return 0; sleep 0.1; done; return 1; }

# ---- the upstream application --------------------------------------------
cat > "$S/backend.strada" <<'APP'
my str $g_name = "?";
my int $g_count = 0;
func cannoli_init(str $config) int {
    foreach my str $part (split(";", $config)) {
        if (index($part, "name=") == 0) { $g_name = substr($part, 5, length($part) - 5); }
    }
    return 1;
}
func cannoli_dispatch(scalar $c) str {
    my str $p = $c->path();
    if ($p eq "/health") { $c->render_text("ok"); return $c->done(); }
    if (index($p, "/evil") >= 0) { $c->render_text("evil=" . $c->header("X-Evil") . " path=" . $c->path()); return $c->done(); }
    if ($p eq "/short") { $g_count = $g_count + 1; $c->set_header("Cache-Control", "max-age=1"); $c->render_text("short " . $g_count); return $c->done(); }
    if ($p eq "/slowcount") { core::usleep(800000); $g_count = $g_count + 1; $c->set_header("Cache-Control", "max-age=60"); $c->render_text("slow " . $g_count); return $c->done(); }
    if ($p eq "/teapot") { $g_count = $g_count + 1; $c->status(418); $c->set_header("Cache-Control", "max-age=60"); $c->render_text("tea " . $g_count); return $c->done(); }
    if (index($p, "/who") >= 0) { $c->render_text($g_name . " " . $p . " " . $c->method()); return $c->done(); }
    if (index($p, "/count") >= 0) { $g_count = $g_count + 1; $c->set_header("Cache-Control", "max-age=60"); $c->render_text("count " . $g_count); return $c->done(); }
    if ($p eq "/nocache") { $g_count = $g_count + 1; $c->set_cookie("s", "1", "/"); $c->render_text("count " . $g_count); return $c->done(); }
    if ($p eq "/headers") {
        $c->render_text("host=" . $c->header("Host") . " xff=" . $c->header("X-Forwarded-For") . " real=" . $c->header("X-Real-IP")
            . " proto=" . $c->header("X-Forwarded-Proto") . " custom=" . $c->header("X-Custom") . " q=" . $c->param("q"));
        return $c->done();
    }
    if ($p eq "/post") { $c->status(201); $c->render_text("got " . core::byte_length($c->body())); return $c->done(); }
    if ($p eq "/big") {
        $c->content_type("application/octet-stream");
        $c->write_body("0123456789abcdef" x 200000);
        return $c->done();
    }
    if ($p eq "/chunks") {
        $c->content_type("text/plain");
        $c->start_chunked();
        my int $i = 0;
        while ($i < 300) { $c->write_chunk(("x" x 9999) . "\n"); $i = $i + 1; }
        $c->end_chunked();
        return $c->done();
    }
    if ($p eq "/cookies") { $c->set_cookie("a", "1", "/"); $c->set_cookie("b", "2", "/"); $c->render_text("c"); return $c->done(); }
    if ($p eq "/ws") {
        my scalar $ws = $c->ws_accept("", "*");
        if (!defined($ws)) { return "no upgrade"; }
        while (1) {
            my scalar $m = $c->ws_recv();
            if (!defined($m)) { last; }
            $c->ws_send($g_name . ":" . $m->{"data"});
        }
        return $c->done();
    }
    return "";
}
APP
B1=$P; B2=$((P+1)); FRONT=$((P+2)); FCGI=$((P+3)); STREAM=$((P+4)); DEAD=$((P+5)); LOOP=$((P+6)); LATE=$((P+7))
TLSB=$((P+8)); FCGI2=$((P+9)); HALF=$((P+10)); UDPB=$((P+11)); UDPS=$((P+12)); STALEB=$((P+13)); TLSB_HTTP=$((P+14))
"$BIN" -h 127.0.0.1 -p $B1 -w 2 -l "$S/backend.strada:name=b1" > "$S/b1.log" 2>&1 &
disown
"$BIN" -h 127.0.0.1 -p $B2 -w 2 -l "$S/backend.strada:name=b2" > "$S/b2.log" 2>&1 &
disown
"$BIN" --fastcgi --socket "127.0.0.1:$FCGI" --demo -w 1 > "$S/fcgi.log" 2>&1 &
disown
"$BIN" --fastcgi --socket "127.0.0.1:$FCGI2" -w 1 -l "$S/backend.strada:name=fcgi" > "$S/fcgi2.log" 2>&1 &
disown
"$BIN" -h 127.0.0.1 -p $STALEB -w 1 -l "$S/backend.strada:name=stale" > "$S/staleb.log" 2>&1 &
disown
# a TLS backend with a certificate for "localhost" from a test CA
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$S/ca.key" -out "$S/ca.pem" -days 2 -subj /CN=EdgeCA >/dev/null 2>&1
openssl req -newkey rsa:2048 -nodes -keyout "$S/lh.key" -out "$S/lh.csr" -subj /CN=localhost >/dev/null 2>&1
printf 'subjectAltName=DNS:localhost\n' > "$S/lh.ext"
openssl x509 -req -in "$S/lh.csr" -CA "$S/ca.pem" -CAkey "$S/ca.key" -CAcreateserial -out "$S/lh.pem" -days 2 -extfile "$S/lh.ext" >/dev/null 2>&1
printf '[server]\nhost = 127.0.0.1\nport = %s\nworkers = 1\n[ssl]\nenabled = 1\nport = %s\ncert = %s\nkey = %s\n' $TLSB_HTTP $TLSB "$S/lh.pem" "$S/lh.key" > "$S/tlsb.conf"
"$BIN" -c "$S/tlsb.conf" -l "$S/backend.strada:name=tls" > "$S/tlsb.log" 2>&1 &
disown
# a TCP backend that answers only after the client has finished sending,
# and a UDP echo backend
python3 - $HALF > /dev/null 2>&1 <<'PY' &
import socket, sys, threading
srv = socket.socket(); srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", int(sys.argv[1]))); srv.listen(16)
def one(c):
    data = b""
    while True:
        d = c.recv(65536)
        if not d: break
        data += d
    c.sendall(b"got %d bytes" % len(data)); c.close()
while True:
    c, _ = srv.accept(); threading.Thread(target=one, args=(c,), daemon=True).start()
PY
HPID=$!
disown
python3 - $UDPB > /dev/null 2>&1 <<'PY' &
import socket, sys
u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.bind(("127.0.0.1", int(sys.argv[1])))
while True:
    d, a = u.recvfrom(65536); u.sendto(b"echo:" + d, a)
PY
UPID=$!
disown
up $B1 /health && up $B2 /health || { fail "backends did not start: $(tail -3 "$S/b1.log")"; echo "$FAILS failure(s)"; exit 1; }

# ---- the front ------------------------------------------------------------
mkdir -p "$S/www/sub" "$S/alias" "$S/cache"
echo "index page" > "$S/www/index.html"
echo "sub file" > "$S/www/sub/f.txt"
echo "fallback" > "$S/www/fallback.html"
echo "aliased" > "$S/alias/a.txt"
printf 'alice:%s\nbob:%s\ncarol:%s\n' "$(openssl passwd -apr1 -salt abcdefgh secret)" \
  "$(openssl passwd -6 -salt saltsalt hunter2)" "{SHA}$(printf 'pw3' | openssl dgst -sha1 -binary | base64)" > "$S/htpasswd"
command -v htpasswd >/dev/null && htpasswd -nbB dave pw4 >> "$S/htpasswd"

cat > "$S/front.conf" <<CONF
[server]
host = 127.0.0.1
port = $FRONT
workers = 2
[log]
access_file = $S/access.log
format = '\$remote_addr "\$request" \$status \$body_bytes_sent host=\$host up=\$upstream_addr cache=\$upstream_cache_status'

[upstream pool]
server = 127.0.0.1:$B1
server = 127.0.0.1:$B2

[upstream failover]
server = 127.0.0.1:$DEAD max_fails=1 fail_timeout=30s
server = 127.0.0.1:$B2

[upstream checked]
server = 127.0.0.1:$LATE
server = 127.0.0.1:$B1
health_check = /health interval=1s fails=1 passes=1 timeout=500ms

[upstream sticky]
server = 127.0.0.1:$B1
server = 127.0.0.1:$B2
ip_hash

[upstream fewest]
server = 127.0.0.1:$B1
server = 127.0.0.1:$B2
least_conn

[upstream spare]
server = 127.0.0.1:$DEAD
server = 127.0.0.1:$B2 backup

[limit_req_zone slow]
key = \$remote_addr
rate = 1r/s

[cache main]
path = $S/cache
max_size = 10M
inactive = 10m

[map \$http_x_tier \$tier]
default = free
gold = premium
~^plat = premium-plus

[geo \$where]
127.0.0.0/8 = loopback
default = elsewhere

[vhost other.test]
names = www.other.test
return = 200 vhost other \$host

[location = /exact]
return = 200 exact match

[location ~ ^/users/[0-9]+$]
return = 200 user \$uri

[location = /inj]
rewrite = ^/inj$ /api/evil/\$arg_p last

[location /sticky/]
proxy_pass = http://sticky/
[location /fewest/]
proxy_pass = http://fewest/
[location /spare/]
proxy_pass = http://spare/
[location /byname/]
proxy_pass = http://localhost:$B1/

[location /guarded/]
root = $S/www
try_files = \$uri =404
fastcgi_pass = 127.0.0.1:$DEAD

[location /pfx/]
return = 200 prefix

[location ^~ /stop/]
return = 200 stop prefix

[location ~ \.(png|gif)$]
return = 200 regex image

[location /deny/]
deny = 127.0.0.1
allow = all
return = 200 should not see this

[location /allowed/]
allow = 127.0.0.0/8
allow = ::1
deny = all
return = 200 allowed

[location /auth/]
auth_basic = Private
auth_basic_user_file = $S/htpasswd
return = 200 welcome \$remote_user

[location /limited/]
limit_req = zone=slow burst=2 nodelay
return = 200 ok

[location /old/]
rewrite = ^/old/(.*)$ /new/\$1 last

[location /new/]
return = 200 new \$uri args=\$args

[location /moved]
rewrite = ^/moved(.*)$ https://example.test/there\$1 permanent

[location /ret]
return = 307 /elsewhere?x=1

[location /static/]
alias = $S/www/
index = index.html
try_files = \$uri \$uri/ /static/fallback.html

[location /files/]
root = $S
alias = $S/alias/

[location /hdr/]
add_header = X-Frame-Options DENY
add_header = X-Served-By cannoli
return = 200 headers

[location /vars]
return = 200 tier=\$tier where=\$where arg=\$arg_a ua=\$http_user_agent

[location /api/]
proxy_pass = http://pool/
proxy_set_header = X-Custom hello

[location /keep/]
proxy_pass = http://pool

[location /hosthdr]
proxy_pass = http://127.0.0.1:$B1/headers
proxy_set_header = Host \$host

[location /fo/]
proxy_pass = http://failover/

[location /hc/]
proxy_pass = http://checked/

[location /teacache/]
proxy_pass = http://127.0.0.1:$B1/
proxy_cache = main

[location /cached/]
proxy_pass = http://127.0.0.1:$B1/
proxy_cache = main
proxy_cache_purge = on

[location /ws]
proxy_pass = http://127.0.0.1:$B1

[location /tlsup/]
proxy_pass = https://localhost:$TLSB/
proxy_ssl_verify = on
proxy_ssl_trusted_certificate = $S/ca.pem

[location /tlswrongname/]
proxy_pass = https://localhost:$TLSB/
proxy_ssl_verify = on
proxy_ssl_name = other.test
proxy_ssl_trusted_certificate = $S/ca.pem

[location /tlsnoverify/]
proxy_pass = https://127.0.0.1:$TLSB/

[location /fcgibig/]
fastcgi_pass = 127.0.0.1:$FCGI2

[location = /big]
fastcgi_pass = 127.0.0.1:$FCGI2

[location /stale/]
proxy_pass = http://127.0.0.1:$STALEB/
proxy_cache = main
proxy_cache_use_stale = error timeout http_502

[location /locked/]
proxy_pass = http://127.0.0.1:$B2/
proxy_cache = main
proxy_cache_lock = on

[location /down/]
proxy_pass = http://127.0.0.1:$DEAD/

[location /php/]
fastcgi_pass = 127.0.0.1:$FCGI
fastcgi_param = SCRIPT_FILENAME /nonexistent\$uri

[location = /hello]
fastcgi_pass = 127.0.0.1:$FCGI

[stream tcp]
listen = 127.0.0.1:$STREAM
proxy_pass = pool

[stream half]
listen = 127.0.0.1:$((P+15))
proxy_pass = 127.0.0.1:$HALF

[stream dns]
listen = udp:127.0.0.1:$UDPS
proxy_pass = 127.0.0.1:$UDPB
proxy_responses = 1
CONF

echo "configuration"
OUT=$("$BIN" -t -c "$S/front.conf" 2>&1)
echo "$OUT" | grep -qi "valid\|ok" && ! echo "$OUT" | grep -qi "error\|invalid" && pass "the front configuration validates" || fail "-t: $OUT"
printf '[server]\nport = %s\n[location bad]\nreturn = 200 x\n[location ~ (unclosed]\nreturn = 200\n[location /x/]\nproxy_pass = http://nosuchupstream_or_bad:port/\nlimit_req = zone=missing\nbogus = 1\n[upstream empty]\n[weird thing]\n[location /typo/]\nproxy_pass = http://bakend/\n[location /noauth/]\nauth_basic = x\n' $FRONT > "$S/bad.conf"
OUT=$("$BIN" -t -c "$S/bad.conf" 2>&1)
for want in "must start with /" "bad regex" "no \[limit_req_zone missing\]" "unknown directive 'bogus'" "has no server" "unknown section \[weird" "proxy_pass" "no such \[upstream\].*bakend" "auth_basic needs auth_basic_user_file"; do
  echo "$OUT" | grep -q "$want" && pass "-t reports: $want" || fail "-t did not report '$want': $(echo "$OUT" | head -12 | tr '\n' '|')"
done

"$BIN" -c "$S/front.conf" > "$S/front.log" 2>&1 &
disown
up $FRONT /exact || { fail "front did not start: $(tail -8 "$S/front.log")"; echo "$FAILS failure(s)"; exit 1; }
U="http://127.0.0.1:$FRONT"
get() { curl -s -m 10 "$@"; }
code() { curl -s -m 10 -o /dev/null -w '%{http_code}' "$@"; }

echo "locations"
[ "$(get $U/exact)" = "exact match" ] && pass "= exact" || fail "exact: $(get $U/exact)"
[ "$(get $U/pfx/a/b)" = "prefix" ] && pass "prefix" || fail "prefix"
[ "$(get $U/stop/x.png)" = "stop prefix" ] && pass "^~ prefix beats a regex" || fail "^~: $(get $U/stop/x.png)"
[ "$(get $U/pfx/x.png)" = "regex image" ] && pass "a regex beats a plain prefix" || fail "regex: $(get $U/pfx/x.png)"
[ "$(get $U/users/42)" = "user /users/42" ] && [ "$(code $U/users/x)" = 404 ] && pass "a regex location with brackets" || fail "bracket regex: $(get $U/users/42)"
[ "$(code $U/unclaimed)" = 404 ] && pass "unclaimed paths go to the application (none here: 404)" || fail "unclaimed: $(code $U/unclaimed)"

echo "vhosts"
[ "$(get -H 'Host: other.test' $U/anything)" = "vhost other other.test" ] && pass "Host header selects a vhost" || fail "vhost: $(get -H 'Host: other.test' $U/anything)"
[ "$(get -H 'Host: www.other.test:8080' $U/x)" = "vhost other www.other.test" ] && pass "alias name, port stripped" || fail "vhost alias"
[ "$(get -H 'Host: other.test' $U/exact)" = "exact match" ] && pass "global locations still apply inside a vhost" || fail "global in vhost: $(get -H 'Host: other.test' $U/exact)"

echo "access, auth, limits"
[ "$(code $U/deny/x)" = 403 ] && pass "deny" || fail "deny: $(code $U/deny/x)"
[ "$(get $U/allowed/x)" = "allowed" ] && pass "allow by network" || fail "allow"
[ "$(code $U/auth/)" = 401 ] && curl -s -m 5 -D - -o /dev/null $U/auth/ | grep -qi '^WWW-Authenticate: Basic realm="Private"' && pass "401 with a challenge" || fail "auth challenge"
[ "$(get -u alice:secret $U/auth/)" = "welcome alice" ] && pass "\$apr1\$ password" || fail "apr1: $(get -u alice:secret $U/auth/)"
[ "$(get -u bob:hunter2 $U/auth/)" = "welcome bob" ] && pass "\$6\$ (crypt) password" || fail "sha-crypt: $(get -u bob:hunter2 $U/auth/)"
[ "$(get -u carol:pw3 $U/auth/)" = "welcome carol" ] && pass "{SHA} password" || fail "sha1: $(get -u carol:pw3 $U/auth/)"
if grep -q '^dave:\$2' "$S/htpasswd"; then [ "$(get -u dave:pw4 $U/auth/)" = "welcome dave" ] && pass "bcrypt password" || fail "bcrypt: $(get -u dave:pw4 $U/auth/)"; fi
[ "$(code -u alice:wrong $U/auth/)" = 401 ] && [ "$(code -u nobody:x $U/auth/)" = 401 ] && pass "wrong password and unknown user refused" || fail "bad credentials accepted"
sleep 3
CODES=$(for i in 1 2 3 4 5; do code $U/limited/; echo -n " "; done)
[ "$CODES" = "200 200 200 503 503 " ] && pass "1r/s burst=2 nodelay: $CODES" || fail "limit: $CODES"

echo "rewrite, return, files, headers, variables"
[ "$(get "$U/old/a/b?k=v")" = "new /new/a/b args=k=v" ] && pass "rewrite ... last, arguments kept" || fail "rewrite: $(get "$U/old/a/b?k=v")"
[ "$(curl -s -m 5 -o /dev/null -w '%{http_code} %{redirect_url}' $U/moved/x)" = "301 https://example.test/there/x" ] && pass "rewrite ... permanent" || fail "permanent: $(curl -s -m 5 -o /dev/null -w '%{http_code} %{redirect_url}' $U/moved/x)"
[ "$(curl -s -m 5 -o /dev/null -w '%{http_code} %{redirect_url}' $U/ret)" = "307 $U/elsewhere?x=1" ] && pass "return 307" || fail "return: $(curl -s -m 5 -o /dev/null -w '%{http_code} %{redirect_url}' $U/ret)"
[ "$(get $U/static/sub/f.txt)" = "sub file" ] && pass "alias + try_files \$uri" || fail "static file: $(get $U/static/sub/f.txt)"
[ "$(get $U/static/)" = "index page" ] && pass "directory -> index" || fail "index: $(get $U/static/)"
[ "$(get $U/static/missing)" = "fallback" ] && pass "try_files falls back to a URI" || fail "fallback: $(get $U/static/missing)"
[ "$(get $U/files/a.txt)" = "aliased" ] && pass "alias" || fail "alias: $(get $U/files/a.txt)"
! get "$U/static/..%2f..%2fetc/passwd" | grep -q "root:" && ! get --path-as-is "$U/static/../../../../etc/passwd" | grep -q "root:" && pass "no escape from the root" || fail "path traversal served"
H=$(curl -s -m 5 -D - -o /dev/null $U/hdr/ | tr -d '\r')
echo "$H" | grep -q "^X-Frame-Options: DENY" && echo "$H" | grep -q "^X-Served-By: cannoli" && pass "add_header" || fail "add_header: $(echo "$H" | tr '\n' '|')"
[ "$(get -H 'X-Tier: gold' -A 'UA/1' "$U/vars?a=7")" = "tier=premium where=loopback arg=7 ua=UA/1" ] && pass "map, geo, \$arg_, \$http_" || fail "vars: $(get -H 'X-Tier: gold' -A 'UA/1' "$U/vars?a=7")"
[ "$(get -H 'X-Tier: platinum' $U/vars | cut -d' ' -f1)" = "tier=premium-plus" ] && pass "map regex entry" || fail "map regex: $(get -H 'X-Tier: platinum' $U/vars)"

echo "HTTP proxy"
R1=$(get $U/api/who); R2=$(get $U/api/who)
[ "$(printf '%s\n%s\n' "$R1" "$R2" | cut -d' ' -f1 | sort | tr '\n' ' ')" = "b1 b2 " ] && pass "round robin over the pool ($R1 / $R2)" || fail "round robin: $R1 / $R2"
[ "$(echo "$R1" | cut -d' ' -f2)" = "/who" ] && pass "location prefix replaced by the proxy_pass URI" || fail "uri mapping: $R1"
[ "$(get $U/keep/who | cut -d' ' -f2)" = "/keep/who" ] && pass "no URI in proxy_pass: the path is passed as is" || fail "uri kept: $(get $U/keep/who)"
R=$(get -H 'X-Forwarded-For: 9.9.9.9' "$U/api/headers?q=1")
echo "$R" | grep -q "xff=9.9.9.9, 127.0.0.1 real=127.0.0.1 proto=http custom=hello q=1" && pass "forwarding headers, proxy_set_header, query" || fail "headers: $R"
echo "$(get -H 'Host: front.test' $U/hosthdr)" | grep -q "^host=front.test " && pass "proxy_set_header Host \$host" || fail "host: $(get -H 'Host: front.test' $U/hosthdr)"
head -c 50000 /dev/urandom > "$S/blob"
[ "$(curl -s -m 10 -w ' %{http_code}' --data-binary @"$S/blob" $U/api/post)" = "got 50000 201" ] && pass "POST body (50 KB binary) and status" || fail "post: $(curl -s -m 10 -w ' %{http_code}' --data-binary @"$S/blob" $U/api/post)"
[ "$(get $U/api/big | wc -c)" = 3200000 ] && pass "3.2 MB response (streamed)" || fail "big: $(get $U/api/big | wc -c)"
[ "$(get $U/api/chunks | wc -c)" = 3000000 ] && pass "chunked upstream response re-framed" || fail "chunks: $(get $U/api/chunks | wc -c)"
[ "$(curl -s -m 5 -D - -o /dev/null $U/api/cookies | grep -ci '^set-cookie:')" = 2 ] && pass "two Set-Cookie headers pass through" || fail "cookies"
[ "$(code $U/down/x)" = 502 ] && pass "unreachable upstream: 502" || fail "down: $(code $U/down/x)"
H=$(curl -s -m 5 -I $U/api/who | tr -d '\r')
echo "$H" | grep -qi "^content-length: [1-9]" && pass "HEAD through the proxy keeps the upstream's Content-Length" || fail "proxied HEAD: $(echo "$H" | grep -i content-length)"
R=$(get "$U/inj?p=a%0d%0aX-Evil:%201")
echo "$R" | grep -q "^evil= " && echo "$R" | grep -q "%0D%0A" && pass "CR LF from a variable cannot reach the upstream request ($R)" || fail "injection: $R"
[ "$(get $U/byname/who | cut -d' ' -f1)" = "b1" ] && pass "upstream by host name (localhost)" || fail "hostname upstream: $(get $U/byname/who)"
ST=$(for i in 1 2 3 4; do get $U/sticky/who | cut -d' ' -f1; done | sort -u | wc -l)
[ "$ST" = 1 ] && pass "ip_hash: the same client always reaches the same peer" || fail "ip_hash spread over $ST peers"
[ -n "$(get $U/fewest/who)" ] && pass "least_conn answers" || fail "least_conn"
[ "$(for i in 1 2 3; do get $U/spare/who | cut -d' ' -f1; done | sort -u | tr '\n' ' ')" = "b2 " ] && pass "backup peer used when the primary is down" || fail "backup"
[ "$(code $U/guarded/nope.php)" = 404 ] && pass "try_files = \$uri =404 in front of fastcgi_pass" || fail "guard: $(code $U/guarded/nope.php)"
FO=$(for i in 1 2 3 4; do get $U/fo/who | cut -d' ' -f1; done | sort -u | tr '\n' ' ')
[ "$FO" = "b2 " ] && pass "failover past a dead peer (every request answered by b2)" || fail "failover: $FO"
sleep 2.5
HC=$(for i in 1 2 3 4; do get $U/hc/who | cut -d' ' -f1; done | sort -u | tr '\n' ' ')
[ "$HC" = "b1 " ] && pass "health check took the dead peer out" || fail "health check: $HC"
"$BIN" -h 127.0.0.1 -p $LATE -w 1 -l "$S/backend.strada:name=b3" > "$S/b3.log" 2>&1 &
disown
up $LATE /health; sleep 2.5
HC=$(for i in 1 2 3 4 5 6; do get $U/hc/who | cut -d' ' -f1; done | sort -u | tr '\n' ' ')
[ "$HC" = "b1 b3 " ] && pass "and put it back when it came up" || fail "health recovery: $HC"

echo "WebSocket through the proxy"
R=$(python3 - $FRONT <<'PY'
import socket, sys, os, base64
port = int(sys.argv[1])
s = socket.create_connection(("127.0.0.1", port)); s.settimeout(5)
key = base64.b64encode(os.urandom(16)).decode()
s.sendall(("GET /ws HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n" % (port, key)).encode())
buf = b""
while b"\r\n\r\n" not in buf: buf += s.recv(4096)
if b" 101 " not in buf.split(b"\r\n")[0]: print("no 101:", buf[:60]); sys.exit()
rest = buf.split(b"\r\n\r\n", 1)[1]
out = []
for msg in (b"one", b"two"):
    m = os.urandom(4)
    s.sendall(bytes([0x81, 0x80 | len(msg)]) + m + bytes(b ^ m[i % 4] for i, b in enumerate(msg)))
    while len(rest) < 2: rest += s.recv(4096)
    n = rest[1] & 0x7f
    while len(rest) < 2 + n: rest += s.recv(4096)
    out.append(rest[2:2 + n].decode()); rest = rest[2 + n:]
print(" ".join(out))
PY
)
[ "$R" = "b1:one b1:two" ] && pass "WebSocket upgrade proxied both ways" || fail "websocket: $R"

echo "TLS to upstreams"
up $TLSB_HTTP /health
[ "$(get $U/tlsup/who | cut -d' ' -f1)" = "tls" ] && pass "https upstream, certificate verified against proxy_ssl_trusted_certificate" || fail "verified tls: $(get $U/tlsup/who)"
[ "$(code $U/tlswrongname/who)" = 502 ] && pass "a name the certificate does not cover is refused (502)" || fail "wrong name: $(code $U/tlswrongname/who)"
[ "$(get $U/tlsnoverify/who | cut -d' ' -f1)" = "tls" ] && pass "proxy_ssl_verify off (the default) accepts it" || fail "unverified tls: $(get $U/tlsnoverify/who)"

echo "cache"
A=$(get $U/cached/count); B=$(get $U/cached/count)
[ "$A" = "$B" ] && [ -n "$A" ] && pass "second request served from the cache ($A)" || fail "cache: '$A' then '$B'"
get $U/cached/nocache > /dev/null; get $U/cached/nocache > /dev/null; sleep 0.2
[ "$(grep -c '"GET /cached/nocache HTTP/1.1" 200 .* cache=MISS$' "$S/access.log")" = 2 ] && pass "a response with Set-Cookie is not cached" || fail "set-cookie cached: $(grep nocache "$S/access.log" | tr '\n' '|')"
get -u x:y "$U/cached/count?auth=1" > /dev/null; sleep 0.2
grep -q '"GET /cached/count?auth=1 HTTP/1.1" 200 .* cache=BYPASS$' "$S/access.log" && pass "a request with Authorization bypasses the cache" || fail "auth not bypassed: $(grep 'auth=1' "$S/access.log" | tail -1)"
[ -n "$(find "$S/cache" -type f 2>/dev/null | head -1)" ] && pass "cache entries are files under path" || fail "no cache files"
# (the backend has two workers with a counter each: compare cache status, not counts)
get $U/teacache/teapot > /dev/null; get $U/teacache/teapot > /dev/null; sleep 0.2
[ "$(grep -c '"GET /teacache/teapot HTTP/1.1" 418 .* cache=HIT$' "$S/access.log")" = 0 ] && [ "$(grep -c '"GET /teacache/teapot HTTP/1.1" 418 .* cache=MISS$' "$S/access.log")" = 2 ] \
  && pass "a non-200 response is not cached despite max-age" || fail "418 cached: $(grep teapot "$S/access.log" | tr '\n' '|')"
get -r 0-3 $U/cached/count > /dev/null
cached_as() { sleep 0.2; grep -c "\"GET /cached/count HTTP/1.1\" 200 .* cache=$1\$" "$S/access.log"; }
get $U/cached/count > /dev/null; H1=$(cached_as HIT); M1=$(cached_as MISS)
PC=$(curl -s -m 5 -X PURGE -o /dev/null -w '%{http_code}' $U/cached/count); get $U/cached/count > /dev/null
H2=$(cached_as HIT); M2=$(cached_as MISS)
[ "$PC" = 200 ] && [ "$H1" -ge 1 ] && [ "$H2" = "$H1" ] && [ "$M2" = $((M1 + 1)) ] && pass "PURGE removes the entry (next GET fetches again)" || fail "purge: status $PC, HIT $H1 then $H2, MISS $M1 then $M2"
[ "$(curl -s -m 5 -X PURGE -o /dev/null -w '%{http_code}' $U/cached/nothing-here)" = 404 ] && pass "PURGE of something not cached: 404" || fail "purge 404"
up $STALEB /health
SA=$(get $U/stale/short); sleep 1.2; stop $STALEB; sleep 0.8
SB=$(get $U/stale/short)
[ -n "$SA" ] && [ "$SA" = "$SB" ] && pass "an expired entry is served when the upstream is down (proxy_cache_use_stale)" || fail "stale: '$SA' then '$SB'"

echo "FastCGI client"
curl -s -m 20 -D "$S/fh" -o "$S/fb" $U/big
[ "$(wc -c < "$S/fb")" = 3200000 ] && grep -qi "^transfer-encoding: chunked" "$S/fh" && pass "a 3.2 MB FastCGI response is streamed (chunked)" || fail "fastcgi big: $(wc -c < "$S/fb") $(grep -i transfer "$S/fh")"
[ "$(get $U/fcgibig/who | cut -d' ' -f1)" = "fcgi" ] && pass "a library behind cannoli --fastcgi" || fail "fcgi library: $(get $U/fcgibig/who)"
[ "$(get $U/hello)" = "Hello, World!" ] && pass "fastcgi_pass to a FastCGI server" || fail "fastcgi: $(get $U/hello | head -3)"
[ "$(code $U/php/hello)" = 404 ] && pass "its status passes through (/php/hello is not one of its routes)" || fail "fastcgi status: $(code $U/php/nosuch)"

echo "TCP stream proxy"
S1=$(curl -s -m 5 "http://127.0.0.1:$STREAM/who"); S2=$(curl -s -m 5 "http://127.0.0.1:$STREAM/who")
[ "$(printf '%s\n%s\n' "$S1" "$S2" | cut -d' ' -f1 | sort | tr '\n' ' ')" = "b1 b2 " ] && pass "TCP connections relayed to the pool ($S1 / $S2)" || fail "stream: '$S1' / '$S2'"

echo "stream half-close and UDP"
R=$(python3 - $((P+15)) <<'PY'
import socket, sys
s = socket.create_connection(("127.0.0.1", int(sys.argv[1]))); s.settimeout(5)
s.sendall(b"x" * 100000); s.shutdown(socket.SHUT_WR)
out = b""
try:
    while True:
        d = s.recv(65536)
        if not d: break
        out += d
except Exception as e: out += b" ERR " + str(e).encode()
print(out.decode())
PY
)
[ "$R" = "got 100000 bytes" ] && pass "half-close: the reply after the client stopped sending gets through" || fail "half-close: $R"
R=$(python3 - $UDPS <<'PY'
import socket, sys
u = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); u.settimeout(3)
out = []
for m in (b"one", b"two"):
    u.sendto(m, ("127.0.0.1", int(sys.argv[1])))
    try: out.append(u.recvfrom(65536)[0].decode())
    except Exception as e: out.append("timeout")
print(" ".join(out))
PY
)
[ "$R" = "echo:one echo:two" ] && pass "UDP datagrams relayed both ways" || fail "udp: $R"

echo "access log format"
sleep 0.3
grep -q '^127.0.0.1 "GET /api/who HTTP/1.1" 200 [0-9]* host=127.0.0.1 up=127.0.0.1:[0-9]* cache=-$' "$S/access.log" && pass "custom format with upstream variables" || fail "log: $(grep '/api/who' "$S/access.log" | head -1)"
grep -q '"GET /cached/count HTTP/1.1" 200 .* cache=HIT$' "$S/access.log" && pass "\$upstream_cache_status" || fail "cache status not logged: $(grep cached/count "$S/access.log" | tail -1)"
grep -q '"GET /cached/count HTTP/1.1" .* cache=BYPASS$' "$S/access.log" && pass "a Range request bypasses the cache" || fail "range not bypassed: $(grep cached/count "$S/access.log" | tail -1)"
curl -s -m 5 -o /dev/null -A 'evil" "x' "$U/exact"; sleep 0.2
! grep -q 'evil" "x' "$S/access.log" && pass "client values cannot end a quoted log field" || fail "unescaped quote in the log"

echo "loop workers: idle tunnels, delayed requests"
sed -e "s/^port = $FRONT\$/port = $LOOP/" -e "s/^workers = 2\$/workers = 1\nloop_workers = 1\naio = on/" -e '/^\[stream /,$d' \
    -e 's/^limit_req = zone=slow burst=2 nodelay$/limit_req = zone=slow burst=2/' "$S/front.conf" > "$S/loop.conf"
"$BIN" -c "$S/loop.conf" > "$S/loop.log" 2>&1 &
disown
up $LOOP /exact || fail "loop front did not start: $(tail -3 "$S/loop.log")"
R=$(python3 - $LOOP $STREAM <<'PY'
import socket, sys, time, os, base64, urllib.request
loop, stream = int(sys.argv[1]), int(sys.argv[2])
# an idle WebSocket through the loop front, and an idle TCP connection through the stream proxy
w = socket.create_connection(("127.0.0.1", loop)); w.settimeout(5)
w.sendall(("GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n" % base64.b64encode(os.urandom(16)).decode()).encode())
buf = b""
while b"\r\n\r\n" not in buf: buf += w.recv(4096)
t = socket.create_connection(("127.0.0.1", stream))
time.sleep(0.3)
t0 = time.time()
a = urllib.request.urlopen("http://127.0.0.1:%d/exact" % loop, timeout=5).read()
b = urllib.request.urlopen("http://127.0.0.1:%d/who" % stream, timeout=5).read()
print("%s %s %.2f" % (a.decode(), b.decode().split()[0], time.time() - t0))
PY
)
echo "$R" | grep -q "^exact match b[12] 0\." && pass "requests served while a WebSocket and a stream connection sit idle ($R)" || fail "idle tunnels block: $R"
sleep 3
T0=$(date +%s%N); CODES=$(for i in 1 2 3; do curl -s -m 10 -o /dev/null -w '%{http_code} ' http://127.0.0.1:$LOOP/limited/; done); T1=$(date +%s%N)
MS=$(( (T1 - T0) / 1000000 ))
[ "$CODES" = "200 200 200 " ] && [ $MS -ge 1500 ] && pass "limit_req without nodelay delays the burst in a loop worker ($CODES in ${MS} ms)" || fail "delay: $CODES in ${MS} ms"
L=$(python3 - $LOOP <<'PY'
import sys, threading, urllib.request
port = int(sys.argv[1]); out = []
def one():
    out.append(urllib.request.urlopen("http://127.0.0.1:%d/locked/slowcount" % port, timeout=10).read().decode())
ts = [threading.Thread(target=one) for _ in range(3)]
[t.start() for t in ts]; [t.join() for t in ts]
print(len(set(out)), out[0])
PY
)
[ "$(echo "$L" | cut -d' ' -f1)" = 1 ] && pass "proxy_cache_lock: three concurrent misses, one fetch ($L)" || fail "cache lock: $L"
head -c 4000000 /dev/urandom > "$S/www/aio.bin"
[ "$(curl -s -m 20 "http://127.0.0.1:$LOOP/static/aio.bin" | cmp - "$S/www/aio.bin" && echo same)" = same ] && pass "aio = on: a 4 MB file read on helper threads arrives intact" || fail "aio file"
stop $LOOP

echo "reload"
sed -i "s|return = 200 exact match|return = 200 exact reloaded|" "$S/front.conf"
MPID=$(ss -ltnpH "sport = :$FRONT" | grep -o "pid=[0-9]*" | cut -d= -f2 | sort -n | head -1)
kill -HUP $MPID; sleep 2.5
[ "$(get $U/exact)" = "exact reloaded" ] && pass "SIGHUP applies a changed location" || fail "reload: $(get $U/exact)"
echo "[location ~ (broken]" >> "$S/front.conf"
kill -HUP $MPID; sleep 1.5
[ "$(get $U/exact)" = "exact reloaded" ] && grep -q "invalid configuration, keeping the running one" "$S/front.log" && pass "a broken configuration is refused on reload" || fail "bad reload: $(get $U/exact)"

[ $FAILS -eq 0 ] && echo "All edge tests passed!" || { echo "$FAILS failure(s)"; exit 1; }
