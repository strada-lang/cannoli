#!/bin/bash
# Nested locations ([location OUTER > INNER]): nginx's search order (nested
# prefixes and regexes before the outer level's regexes, "^~", "="),
# inheritance of access rules / auth / headers / root from the outer
# location, vhosts, and the configuration errors for impossible nesting.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${BIN:-$ROOT/cannoli}"
for tool in curl htpasswd; do command -v $tool >/dev/null || { echo "SKIP: $tool not installed"; exit 0; }; done
P=$(( 20000 + RANDOM % 15000 ))
S="$(mktemp -d)"
stop() { for pid in $(ss -ltnpH "sport = :$1" 2>/dev/null | grep -o "pid=[0-9]*" | cut -d= -f2 | sort -u); do kill -9 "$pid" 2>/dev/null; done; }
cleanup() { stop $P; rm -rf "$S"; }
trap cleanup EXIT
FAILS=0
pass() { echo "  PASS: $*"; }
fail() { echo "  FAIL: $*"; FAILS=$((FAILS+1)); }
htpasswd -bc "$S/pw" admin secret >/dev/null 2>&1
mkdir -p "$S/www/docs/img"
echo "doc page" > "$S/www/docs/a.html"
echo "png" > "$S/www/docs/img/x.png"
cat > "$S/n.conf" <<CONF
[server]
host = 127.0.0.1
port = $P
workers = 1

[location /api/]
add_header = X-Level api
return = 200 api

[location /api/ > /api/admin/]
auth_basic = Admin
auth_basic_user_file = $S/pw
return = 200 admin

[location /api/ > /api/admin/ > = /api/admin/ping]
auth_basic = off
return = 200 ping

[location /api/ > ~ \.json\$]
return = 200 json

[location /api/ > /api/internal/]
deny = all
return = 200 internal

[location ~ \.json\$]
return = 200 outer-json

[location ^~ /static/]
return = 200 static

[location /static/ > ~ \.css\$]
return = 200 css

[location /docs/]
root = $S/www
add_header = X-Docs 1

[location /docs/ > /docs/img/]
add_header = X-Img 1

[vhost nest.test]
[location /v/]
host = nest.test
return = 200 v
[location /v/ > /v/deep/]
return = 200 v-deep
CONF
OUT=$("$BIN" -t -c "$S/n.conf" 2>&1)
echo "$OUT" | grep -qi "error\|invalid" && fail "-t: $OUT" || pass "the configuration validates"
"$BIN" -c "$S/n.conf" > "$S/log" 2>&1 &
disown
for _ in $(seq 1 80); do curl -s -o /dev/null "http://127.0.0.1:$P/" && break; sleep 0.1; done
U="http://127.0.0.1:$P"
get() { curl -s -m 5 "$@"; }
code() { curl -s -m 5 -o /dev/null -w '%{http_code}' "$@"; }

[ "$(get $U/api/x)" = "api" ] && pass "the outer location when nothing nested matches" || fail "outer: $(get $U/api/x)"
[ "$(code $U/api/admin/users)" = 401 ] && [ "$(get -u admin:secret $U/api/admin/users)" = "admin" ] && pass "a nested prefix, with its own auth" || fail "nested prefix: $(code $U/api/admin/users)"
[ "$(get $U/api/admin/ping)" = "ping" ] && pass "three levels deep: = inside a nested prefix" || fail "deep exact: $(get $U/api/admin/ping)"
[ "$(get $U/api/list.json)" = "json" ] && pass "a nested regex wins over the outer level's regex" || fail "nested regex: $(get $U/api/list.json)"
[ "$(get $U/other/list.json)" = "outer-json" ] && pass "the outer regex elsewhere" || fail "outer regex: $(get $U/other/list.json)"
[ "$(get $U/api/admin/x.json)" = "json" ] && pass "a regex nested in /api/ also covers /api/admin/ (nginx order)" || fail "regex under deeper prefix: $(get $U/api/admin/x.json)"
[ "$(code $U/api/internal/x)" = 403 ] && pass "deny in a nested location" || fail "nested deny: $(code $U/api/internal/x)"
curl -s -m 5 -D - -o /dev/null $U/api/internal/x -u admin:secret | tr -d '\r' | grep -qi "^x-level: api" && pass "add_header inherited from the outer location" || fail "inherit add_header: $(curl -s -m 5 -D - -o /dev/null $U/api/internal/x | tr -d '\r' | grep -i x-level)"
[ "$(get $U/static/a.css)" = "css" ] && pass "^~ stops outer regexes but not its own nested ones" || fail "^~ nested: $(get $U/static/a.css)"
[ "$(get $U/static/a.json)" = "static" ] && pass "^~ keeps the outer regex out" || fail "^~ outer regex: $(get $U/static/a.json)"
H=$(curl -s -m 5 -D - $U/docs/img/x.png | tr -d '\r')
echo "$H" | grep -q "^png" && echo "$H" | grep -qi "^x-img: 1" && pass "root inherited: a nested location serves files" || fail "nested root: $(echo "$H" | tail -3)"
[ "$(get -H 'Host: nest.test' $U/v/deep/1)" = "v-deep" ] && [ "$(get -H 'Host: nest.test' $U/v/1)" = "v" ] && pass "nested locations inside a vhost's location" || fail "vhost nested: $(get -H 'Host: nest.test' $U/v/deep/1)"
stop $P

echo "configuration errors"
bad() {
  printf '[server]\nport = %s\n%b\n' $P "$1" > "$S/bad.conf"
  OUT=$("$BIN" -t -c "$S/bad.conf" 2>&1)
  echo "$OUT" | grep -q "$2" && pass "$3" || fail "$3: $OUT"
}
bad '[location /a/ > /a/b/]\nreturn = 200 x' "no \[location /a/\] above" "nesting in an undeclared location"
bad '[location /a/]\nreturn = 200 a\n[location /a/ > /b/]\nreturn = 200 b' "outside the location" "a nested prefix outside its outer one"
bad '[location = /a]\nreturn = 200 a\n[location = /a > ~ x]\nreturn = 200 b' "exact (=) location" "nothing nests in an exact location"

[ $FAILS -eq 0 ] && echo "All nested-location tests passed!" || { echo "$FAILS failure(s)"; exit 1; }
