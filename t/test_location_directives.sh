#!/bin/bash
# Every [location] directive, each checked for its effect (not just that
# the configuration loads). CGI scripts: t/test_cgi_scripts.sh; nested
# locations: t/test_nested_locations.sh; upstream TLS (proxy_ssl_*),
# WebSocket tunnels and streams: t/test_edge.sh; SNI/OCSP: t/test_edge_tls.sh.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${BIN:-$ROOT/cannoli}"
for tool in curl python3 htpasswd; do command -v $tool >/dev/null || { echo "SKIP: $tool not installed"; exit 0; }; done
P=$(( 20000 + RANDOM % 15000 )); B=$((P+1)); F=$((P+2)); D1=$((P+3)); D2=$((P+4))
S="$(mktemp -d)"
stop() { for pid in $(ss -ltnpH "sport = :$1" 2>/dev/null | grep -o "pid=[0-9]*" | cut -d= -f2 | sort -u); do kill -9 "$pid" 2>/dev/null; done; }
cleanup() { stop $P; stop $B; stop $F; rm -rf "$S"; }
trap cleanup EXIT
FAILS=0
pass() { echo "  PASS: $*"; }
fail() { echo "  FAIL: $*"; FAILS=$((FAILS+1)); }
python3 "$ROOT/t/directive_backends.py" $B $F > "$S/backends.log" 2>&1 &
disown
htpasswd -bc "$S/pw" alice secret >/dev/null 2>&1
mkdir -p "$S/www/dir" "$S/www/listing" "$S/alias" "$S/cache" "$S/php"
echo '<?php echo "secret source";' > "$S/php/index.php"
echo "index file" > "$S/www/dir/start.html"
echo "a" > "$S/www/listing/a.txt"; echo "b" > "$S/www/listing/b.txt"
echo "aliased file" > "$S/alias/f.txt"
echo "root file" > "$S/www/r.txt"
echo "spa shell" > "$S/www/shell.html"
python3 -c "print('compress me ' * 5000)" > "$S/www/big.txt"
cat > "$S/lib.strada" <<'APP'
func cannoli_dispatch(scalar $c) str {
    $c->render_text("lib path_info=" . $c->path_info());
    return $c->done();
}
APP
cat > "$S/d.conf" <<CONF
[server]
host = 127.0.0.1
port = $P
workers = 3

[limit_req_zone tight]
rate = 1r/m
[cache c1]
path = $S/cache

[upstream deadfirst]
server = 127.0.0.1:$D1
server = 127.0.0.1:$B backup
[upstream deadfirst2]
server = 127.0.0.1:$D2
server = 127.0.0.1:$B backup

[vhost only.test]
[location /hostonly/]
host = only.test
return = 200 for only.test

[location /acl/]
allow = 10.0.0.0/8
deny = all
return = 200 acl
[location /acl-ok/]
allow = 127.0.0.1
deny = all
return = 200 acl-ok
[location /auth/]
auth_basic = Secret
auth_basic_user_file = $S/pw
return = 200 user=\$remote_user
[location /limited/]
limit_req = zone=tight burst=0
limit_req_status = 429
return = 200 limited
[location /old/]
rewrite = ^/old/(.*)\$ /new/\$1 last
[location /new/]
return = 200 new \$uri
[location /rq/]
rewrite = ^/rq/(.*)\$ /moved/\$1?a=1 redirect
[location /ret]
return = 307 https://example.org\$request_uri
[location /r/]
root = $S/www
rewrite = ^/r/(.*)\$ /\$1 break
[location /idx/]
alias = $S/www/dir/
index = start.html
[location /ls/]
alias = $S/www/listing/
autoindex = on
[location /al/]
alias = $S/alias/
[location /spa/]
root = $S/www
try_files = \$uri /shell.html
[location = /shell.html]
root = $S/www
[location /hdr/]
add_header = X-One 1
add_header = X-Two \$request_method
return = 200 hdr
[location /lib/]
library = $S/lib.strada
[location /exp/]
alias = $S/www/
expires = 1h
[location /cmp/]
alias = $S/www/
compress = on
[location /body/]
client_max_body_size = 1K
proxy_pass = http://127.0.0.1:$B/echo

[location /px/]
proxy_pass = http://127.0.0.1:$B/
proxy_set_header = X-Added hello-\$remote_addr
proxy_set_header = User-Agent
proxy_hide_header = X-Secret
[location /px10/]
proxy_pass = http://127.0.0.1:$B/
proxy_http_version = 1.0
[location /pxslow/]
proxy_pass = http://127.0.0.1:$B/
proxy_read_timeout = 1s
[location /pxconn/]
proxy_pass = http://10.255.255.1:81/
proxy_connect_timeout = 1s
[location /tries1/]
proxy_pass = http://deadfirst/
proxy_next_upstream_tries = 1
[location /triesall/]
proxy_pass = http://deadfirst2/
[location /nows/]
proxy_pass = http://127.0.0.1:$B/
proxy_websocket = off
[location /ws/]
proxy_pass = http://127.0.0.1:$B/

[location /c/]
proxy_pass = http://127.0.0.1:$B/
proxy_cache = c1
proxy_cache_valid = 200 2s
proxy_cache_valid = 404 10s
proxy_cache_purge = on
add_header = X-Cache \$upstream_cache_status
[location /ck/]
proxy_pass = http://127.0.0.1:$B/
proxy_cache = c1
proxy_cache_valid = 1m
proxy_cache_key = \$uri
add_header = X-Cache \$upstream_cache_status
[location /lock/]
proxy_pass = http://127.0.0.1:$B/
proxy_cache = c1
proxy_cache_valid = 1m
proxy_cache_lock = on
[location /lockto/]
proxy_pass = http://127.0.0.1:$B/
proxy_cache = c1
proxy_cache_valid = 1m
proxy_cache_lock = on
proxy_cache_lock_timeout = 200ms
[location /stale/]
proxy_pass = http://127.0.0.1:$B/
proxy_cache = c1
proxy_cache_valid = 1s
proxy_cache_use_stale = http_500 error
add_header = X-Cache \$upstream_cache_status

[location /fcgi/]
fastcgi_pass = 127.0.0.1:$F
root = /srv/php
fastcgi_index = main.php
fastcgi_param = APP_MODE testing-\$request_method
[location /wp/]
alias = $S/php/
index = index.php
try_files = \$uri \$uri/ /wp/index.php?\$args
[location ~ \.php\$]
alias = $S/php/
fastcgi_pass = 127.0.0.1:$F
[location ^~ /fcgislow/]
fastcgi_pass = 127.0.0.1:$F
fastcgi_read_timeout = 1s
CONF
OUT=$("$BIN" -t -c "$S/d.conf" 2>&1); echo "$OUT" | grep -q "is valid" && pass "the configuration validates" || fail "-t: $OUT"
"$BIN" -c "$S/d.conf" > "$S/server.log" 2>&1 &
disown
for _ in $(seq 1 80); do curl -s -o /dev/null "http://127.0.0.1:$P/acl-ok/" && break; sleep 0.1; done
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:$B/echo" && break; sleep 0.1; done
U="http://127.0.0.1:$P"
get() { curl -s -m 10 "$@"; }
code() { curl -s -m 10 -o /dev/null -w '%{http_code}' "$@"; }
hdr() { curl -s -m 10 -D - -o /dev/null "$@" | tr -d '\r'; }

echo "access, auth, limits"
[ "$(get -H 'Host: only.test' $U/hostonly/)" = "for only.test" ] && [ "$(code $U/hostonly/)" = 404 ] && pass "host: the location exists only for its vhost" || fail "host: $(code $U/hostonly/)"
[ "$(code $U/acl/)" = 403 ] && [ "$(get $U/acl-ok/)" = "acl-ok" ] && pass "allow / deny" || fail "acl: $(code $U/acl/) $(get $U/acl-ok/)"
[ "$(code $U/auth/)" = 401 ] && hdr $U/auth/ | grep -q '^WWW-Authenticate: Basic realm="Secret"' && [ "$(get -u alice:secret $U/auth/)" = "user=alice" ] && [ "$(code -u alice:wrong $U/auth/)" = 401 ] \
  && pass "auth_basic, auth_basic_user_file (\$remote_user)" || fail "auth"
C1=$(code $U/limited/); C2=$(code $U/limited/)
[ "$C1" = 200 ] && [ "$C2" = 429 ] && pass "limit_req, limit_req_status (429 instead of 503)" || fail "limit: $C1 $C2"
[ "$(code --data-binary @"$S/www/big.txt" $U/body/)" = 413 ] && [ "$(get --data-binary 'small' $U/body/)" = "posted 5" ] && pass "client_max_body_size" || fail "body size: $(code --data-binary @"$S/www/big.txt" $U/body/)"

echo "rewrite, return, files, headers"
[ "$(get "$U/old/x?y=1")" = "new /new/x" ] && pass "rewrite ... last (searches again)" || fail "rewrite: $(get "$U/old/x?y=1")"
hdr "$U/rq/x?q=2" | grep -q "^Location: /moved/x?a=1&q=2" && pass "a redirecting rewrite keeps the query string, after its own" || fail "redirect query: $(hdr "$U/rq/x?q=2" | grep -i location)"
H=$(hdr "$U/ret?a=1"); echo "$H" | head -1 | grep -q " 307" && echo "$H" | grep -q "^Location: https://example.org/ret?a=1" && pass "return 307 with a URL" || fail "return: $(echo "$H" | head -2)"
[ "$(get $U/r/r.txt)" = "root file" ] && pass "rewrite ... break, then root" || fail "break: $(get $U/r/r.txt)"
[ "$(get $U/idx/)" = "index file" ] && pass "index" || fail "index: $(get $U/idx/ | head -c 80)"
L=$(get $U/ls/); echo "$L" | grep -q "a.txt" && echo "$L" | grep -q "b.txt" && pass "autoindex" || fail "autoindex: $(echo "$L" | head -c 120)"
[ "$(code $U/al/)" != 200 ] || ! get $U/al/ | grep -q "f.txt"; [ "$(get $U/al/f.txt)" = "aliased file" ] && pass "alias" || fail "alias"
[ "$(get $U/spa/deep/route)" = "spa shell" ] && [ "$(get $U/spa/../r.txt)" != "spa shell" ] && pass "try_files fallback" || fail "try_files: $(get $U/spa/deep/route)"
H=$(hdr $U/hdr/); echo "$H" | grep -q "^X-One: 1" && echo "$H" | grep -q "^X-Two: GET" && pass "add_header (twice, with a variable)" || fail "add_header"
[ "$(get $U/lib/a/b)" = "lib path_info=/a/b" ] && pass "library (path_info after the prefix)" || fail "library: $(get $U/lib/a/b)"
hdr $U/exp/r.txt | grep -qi "^Cache-Control:.*max-age=3600" && pass "expires" || fail "expires: $(hdr $U/exp/r.txt | grep -i cache)"
H=$(hdr -H 'Accept-Encoding: gzip' $U/cmp/big.txt); echo "$H" | grep -qi "^Content-Encoding: \(gzip\|br\)" && pass "compress" || fail "compress: $(echo "$H" | grep -i encoding)"

echo "proxy"
E=$(get -A 'curl-agent' $U/px/echo/path?q=1)
echo "$E" | head -1 | grep -q "^GET /echo/path?q=1 HTTP/1.1" && pass "proxy_pass with a URI part (prefix replaced)" || fail "proxy uri: $(echo "$E" | head -1)"
echo "$E" | grep -q "^x-added: hello-127.0.0.1" && ! echo "$E" | grep -q "^user-agent:" && pass "proxy_set_header (set, and removed with an empty value)" || fail "set_header: $E"
H=$(hdr $U/px/hdrs); ! echo "$H" | grep -qi "^x-secret" && echo "$H" | grep -qi "^x-keep: kept" && pass "proxy_hide_header" || fail "hide: $(echo "$H" | grep -i x-)"
[ "$(get $U/px10/echo | head -1)" = "GET /echo HTTP/1.0" ] && [ "$(get $U/px/echo | head -1)" = "GET /echo HTTP/1.1" ] && pass "proxy_http_version 1.0" || fail "http_version: $(get $U/px10/echo | head -1)"
H=$(hdr $U/px/empty); echo "$H" | head -1 | grep -q " 200" && echo "$H" | grep -qi "^x-empty: yes" && pass "an empty upstream body (Content-Length: 0) is not mistaken for a truncated one" || fail "empty body: $(echo "$H" | head -1)"
H=$(hdr $U/px/nocontent); echo "$H" | head -1 | grep -q " 204" && echo "$H" | grep -qi "^x-empty: 204" && pass "a 204 from the upstream" || fail "204: $(echo "$H" | head -1)"
T0=$(date +%s%N); C=$(code $U/pxslow/slow); MS=$(( ($(date +%s%N) - T0) / 1000000 ))
[ "$C" = 504 ] && [ $MS -lt 2500 ] && pass "proxy_read_timeout (504 after ${MS} ms)" || fail "read timeout: $C after $MS ms"
T0=$(date +%s%N); C=$(code $U/pxconn/); MS=$(( ($(date +%s%N) - T0) / 1000000 ))
{ [ "$C" = 502 ] || [ "$C" = 504 ]; } && [ $MS -lt 2500 ] && pass "proxy_connect_timeout ($C after ${MS} ms)" || fail "connect timeout: $C after $MS ms"
[ "$(code $U/tries1/echo)" = 502 ] && pass "proxy_next_upstream_tries = 1 (no second peer)" || fail "tries1: $(code $U/tries1/echo)"
[ "$(get $U/triesall/echo | head -1)" = "GET /echo HTTP/1.1" ] && pass "without it, the next peer answers" || fail "tries all: $(code $U/triesall/echo)"
[ "$(curl -s -m 2 -o /dev/null -w '%{http_code}' -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' $U/ws/x)" = 101 ] \
  && [ "$(curl -s -m 2 -o /dev/null -w '%{http_code}' -H 'Connection: Upgrade' -H 'Upgrade: websocket' -H 'Sec-WebSocket-Version: 13' -H 'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==' $U/nows/x)" = 404 ] \
  && pass "proxy_websocket = off (no upgrade tunnelled)" || fail "proxy_websocket"

echo "cache"
A=$(get $U/c/count/a); Hc=$(hdr $U/c/count/a | grep -i x-cache); B2=$(get $U/c/count/a)
[ "$A" = "n=1" ] && [ "$B2" = "n=1" ] && echo "$Hc" | grep -q HIT && pass "proxy_cache (second request a HIT)" || fail "cache: $A $B2 $Hc"
sleep 2.5
[ "$(get $U/c/count/a)" = "n=2" ] && pass "proxy_cache_valid 200 2s (expired after 2 s)" || fail "valid ttl: $(get $U/c/count/a)"
[ "$(get $U/c/status/404)" = "status 404 n=1" ] && [ "$(get $U/c/status/404)" = "status 404 n=1" ] && pass "proxy_cache_valid 404 10s (404s cached too)" || fail "404 caching"
[ "$(get $U/c/status/500)" = "status 500 n=1" ] && [ "$(get $U/c/status/500)" = "status 500 n=2" ] && pass "unlisted statuses not cached" || fail "500 cached"
[ "$(code -X PURGE $U/c/count/a)" = 200 ] && [ "$(get $U/c/count/a)" = "n=3" ] && pass "proxy_cache_purge" || fail "purge"
[ "$(get "$U/ck/count/k?a=1")" = "n=1" ] && [ "$(get "$U/ck/count/k?a=2")" = "n=1" ] && pass "proxy_cache_key = \$uri (query ignored)" || fail "cache key: $(get "$U/ck/count/k?a=2")"
for i in 1 2 3 4; do get "$U/lock/count/l?slow=1" > "$S/lock.$i" & done; wait
[ "$(for f in "$S"/lock.*; do cat "$f"; echo; done | sort -u)" = "n=1" ] && pass "proxy_cache_lock (four at once: one upstream fetch)" || fail "lock: $(cat "$S"/lock.* | tr '\n' ' ')"
for i in 1 2 3 4; do get "$U/lockto/count/lt?slow=1" > "$S/lockto.$i" & done; wait
[ "$(for f in "$S"/lockto.*; do cat "$f"; echo; done | sort -u | wc -l)" -gt 1 ] && pass "proxy_cache_lock_timeout (waiters gave up after 200 ms and fetched themselves)" || fail "lock timeout: $(cat "$S"/lockto.* | tr '\n' ' ')"
[ "$(get $U/stale/toggle/s)" = "fresh 1" ] && sleep 1.5 && get -s "http://127.0.0.1:$B/set500" >/dev/null
H=$(curl -s -m 10 -D - $U/stale/toggle/s | tr -d '\r')
echo "$H" | grep -q "^fresh 1" && echo "$H" | grep -qi "^X-Cache: STALE" && pass "proxy_cache_use_stale http_500 (expired entry served when the upstream fails)" || fail "stale: $(echo "$H" | tail -1) $(echo "$H" | grep -i x-cache)"

echo "FastCGI"
FP=$(get "$U/fcgi/")
echo "$FP" | grep -qx "SCRIPT_NAME=/fcgi/main.php" && echo "$FP" | grep -qx "SCRIPT_FILENAME=/srv/php/fcgi/main.php" && pass "fastcgi_pass, root, fastcgi_index" || fail "fcgi index: $(echo "$FP" | grep SCRIPT)"
echo "$FP" | grep -qx "APP_MODE=testing-GET" && pass "fastcgi_param (with a variable)" || fail "fcgi param: $(echo "$FP" | grep APP_MODE)"
W=$(get "$U/wp/")
echo "$W" | grep -qx "SCRIPT_NAME=/wp/index.php" && ! echo "$W" | grep -q "secret source" && pass "index: a directory's index.php goes to the PHP location, not out as a file" || fail "index redirect: $(echo "$W" | head -3)"
W=$(get "$U/wp/2024/post/?p=5")
echo "$W" | grep -qx "REQUEST_URI=/wp/2024/post/?p=5" && echo "$W" | grep -qx "QUERY_STRING=p=5" && pass "\$request_uri stays the original after a try_files fallback (REQUEST_URI)" || fail "request_uri: $(echo "$W" | grep -E 'REQUEST_URI|QUERY')"
T0=$(date +%s%N); C=$(code $U/fcgislow/slow.php); MS=$(( ($(date +%s%N) - T0) / 1000000 ))
[ "$C" = 504 ] && [ $MS -lt 2500 ] && pass "fastcgi_read_timeout (504 after ${MS} ms)" || fail "fcgi timeout: $C after $MS ms"

echo "configuration checks"
bad() { printf '[server]\nport = %s\n%b\n' $P "$1" > "$S/bad.conf"; OUT=$("$BIN" -t -c "$S/bad.conf" 2>&1); echo "$OUT" | grep -q "$2" && pass "$3" || fail "$3: $OUT"; }
bad '[location /x/]\npriority = 1\nreturn = 200 x' "unknown directive 'priority'" "an unknown directive is an error"
bad '[location /x/]\nproxy_pass = http://127.0.0.1:9\nproxy_http_version = 2' "1.0 or 1.1" "proxy_http_version checks its value"
bad '[location /x/]\nlimit_req = zone=none\nreturn = 200 x' "no \[limit_req_zone" "limit_req names a zone that exists"
bad '[location /x/]\nproxy_cache = none\nproxy_pass = http://127.0.0.1:9' "no \[cache" "proxy_cache names a cache that exists"
bad '[location /x/]\nexpires = soon\nreturn = 200 x' "bad time" "durations are checked"

! grep -q "exited, respawning" "$S/server.log" && pass "no worker crashed" || fail "crash: $(grep -B2 'exited' "$S/server.log" | head -5)"
[ $FAILS -eq 0 ] && echo "All location directive tests passed!" || { echo "$FAILS failure(s)"; exit 1; }
