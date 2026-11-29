#!/bin/bash
# auth_request: a subrequest to an auth endpoint decides each request.
# Allow / 401 (with the service's WWW-Authenticate) / 403, auth_request_set
# variables (in add_header, proxy_set_header and $c->var()), what the auth
# service is sent (GET, no body, the original URI and method), internal
# locations, an auth check written as a library, auth_request = off in a
# nested location, failures of the auth service, configuration errors.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${BIN:-$ROOT/cannoli}"
for tool in curl python3; do command -v $tool >/dev/null || { echo "SKIP: $tool not installed"; exit 0; }; done
P=$(( 20000 + RANDOM % 15000 )); A=$((P+1)); B=$((P+2)); F=$((P+3)); DEAD=$((P+4))
S="$(mktemp -d)"
stop() { for pid in $(ss -ltnpH "sport = :$1" 2>/dev/null | grep -o "pid=[0-9]*" | cut -d= -f2 | sort -u); do kill -9 "$pid" 2>/dev/null; done; }
cleanup() { stop $P; stop $A; stop $B; rm -rf "$S"; }
trap cleanup EXIT
FAILS=0
pass() { echo "  PASS: $*"; }
fail() { echo "  FAIL: $*"; FAILS=$((FAILS+1)); }

# the auth service: by X-Token; it records what it was sent
python3 - $A "$S/seen" > "$S/auth.log" 2>&1 <<'PY' &
import http.server, sys
seen = sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def reply(self, code, headers=()):
        self.send_response(code)
        for k, v in headers: self.send_header(k, v)
        self.send_header("Content-Length", "0"); self.end_headers()
    def do_GET(self):
        n = int(self.headers.get("Content-Length") or 0)
        open(seen, "w").write("%s %s orig=%s method=%s body=%d\n" % (self.command, self.path, self.headers.get("X-Original-URI"), self.headers.get("X-Original-Method"), n))
        t = self.headers.get("X-Token", "")
        if t == "good": return self.reply(200, [("X-User", "alice"), ("X-Role", "admin")])
        if t == "forbidden": return self.reply(403)
        if t == "boom": return self.reply(500)
        return self.reply(401, [("WWW-Authenticate", 'Bearer realm="api"')])
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
disown
python3 "$ROOT/t/directive_backends.py" $B $F > "$S/backend.log" 2>&1 &
disown
cat > "$S/app.strada" <<'APP'
func cannoli_dispatch(scalar $c) str {
    $c->render_text("app user=" . $c->var("user") . " role=" . $c->var("role"));
    return $c->done();
}
APP
cat > "$S/check.strada" <<'APP'
func cannoli_dispatch(scalar $c) str {
    if ($c->header("X-Key") eq "letmein") { $c->status(204); $c->render_text(""); return $c->done(); }
    $c->status(403);
    $c->render_text("no");
    return $c->done();
}
APP
cat > "$S/a.conf" <<CONF
[server]
host = 127.0.0.1
port = $P
workers = 2

[location = /_auth]
internal = on
proxy_pass = http://127.0.0.1:$A/check
proxy_set_header = X-Original-URI \$request_uri
proxy_set_header = X-Original-Method \$request_method

[location /app/]
auth_request = /_auth
auth_request_set = \$user \$upstream_http_x_user
auth_request_set = \$role \$upstream_http_x_role
add_header = X-User \$user
return = 200 hello \$user

[location /app/ > /app/public/]
auth_request = off
return = 200 public

[location /api/]
auth_request = /_auth
auth_request_set = \$user \$upstream_http_x_user
proxy_pass = http://127.0.0.1:$B/
proxy_set_header = X-User \$user

[location /lib/]
auth_request = /_auth
auth_request_set = \$user \$upstream_http_x_user
auth_request_set = \$role \$upstream_http_x_role
library = $S/app.strada

[location = /_check]
internal = on
library = $S/check.strada
[location /keyed/]
auth_request = /_check
return = 200 keyed ok

[location = /_dead]
internal = on
proxy_pass = http://127.0.0.1:$DEAD/
[location /dead/]
auth_request = /_dead
return = 200 should not
CONF
OUT=$("$BIN" -t -c "$S/a.conf" 2>&1); echo "$OUT" | grep -q "is valid" && pass "the configuration validates" || fail "-t: $OUT"
"$BIN" -c "$S/a.conf" > "$S/server.log" 2>&1 &
disown
for _ in $(seq 1 80); do curl -s -o /dev/null "http://127.0.0.1:$P/app/public/" && break; sleep 0.1; done
for _ in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:$A/" ; [ $? -ne 7 ] && break; sleep 0.1; done
U="http://127.0.0.1:$P"
get() { curl -s -m 10 "$@"; }
code() { curl -s -m 10 -o /dev/null -w '%{http_code}' "$@"; }

H=$(curl -s -m 10 -D - -o /dev/null $U/app/x | tr -d '\r')
echo "$H" | head -1 | grep -q " 401" && echo "$H" | grep -q '^WWW-Authenticate: Bearer realm="api"' && pass "401 from the auth service, with its WWW-Authenticate" || fail "401: $(echo "$H" | head -3 | tr '\n' '|')"
[ "$(code -H 'X-Token: forbidden' $U/app/x)" = 403 ] && pass "403 from the auth service" || fail "403"
H=$(curl -s -m 10 -D - -H 'X-Token: good' "$U/app/x?q=1" | tr -d '\r')
echo "$H" | grep -q "^hello alice" && echo "$H" | grep -q "^X-User: alice" && pass "2xx: allowed; auth_request_set \$user in return and add_header" || fail "allowed: $(echo "$H" | tail -1)"
[ "$(cat "$S/seen")" = "GET /check orig=/app/x?q=1 method=GET body=0" ] && pass "the auth service gets the original URI and method" || fail "seen: $(cat "$S/seen")"
[ "$(get -H 'X-Token: good' $U/api/echo | grep '^x-user:')" = "x-user: alice" ] && pass "the variable reaches a proxied backend (proxy_set_header)" || fail "api: $(get -H 'X-Token: good' $U/api/echo)"
[ "$(get -H 'X-Token: good' --data-binary 'secret body' $U/api/echo)" = "posted 11" ] && pass "the request body still reaches the backend after the check" || fail "post body: $(get -H 'X-Token: good' --data-binary 'secret body' $U/api/echo)"
[ "$(cat "$S/seen")" = "GET /check orig=/api/echo method=POST body=0" ] && pass "a POST: the subrequest is a GET without the body" || fail "post seen: $(cat "$S/seen")"
[ "$(get -H 'X-Token: good' $U/lib/x)" = "app user=alice role=admin" ] && pass "\$c->var() in a library behind auth_request" || fail "lib: $(get -H 'X-Token: good' $U/lib/x)"
[ "$(code $U/_auth)" = 404 ] && [ "$(code $U/_check)" = 404 ] && pass "internal locations are not reachable from outside" || fail "internal: $(code $U/_auth)"
[ "$(get $U/app/public/)" = "public" ] && pass "auth_request = off in a nested location" || fail "off: $(get $U/app/public/)"
[ "$(get -H 'X-Key: letmein' $U/keyed/)" = "keyed ok" ] && [ "$(code -H 'X-Key: nope' $U/keyed/)" = 403 ] && pass "an auth check written as a library (204 allows)" || fail "library auth"
[ "$(code -H 'X-Token: boom' $U/app/x)" = 500 ] && grep -q "auth_request /_auth answered 500" "$S/server.log" && pass "the auth service failing: 500, logged" || fail "boom: $(code -H 'X-Token: boom' $U/app/x)"
[ "$(code $U/dead/)" = 500 ] && pass "the auth service down: 500" || fail "dead: $(code $U/dead/)"

echo "configuration errors"
bad() { printf '[server]\nport = %s\n%b\n' $P "$1" > "$S/bad.conf"; OUT=$("$BIN" -t -c "$S/bad.conf" 2>&1); echo "$OUT" | grep -q "$2" && pass "$3" || fail "$3: $OUT"; }
bad '[location /x/]\nauth_request = http://auth/\nreturn = 200 x' "is a URI" "auth_request takes a URI"
bad '[location /x/]\nauth_request_set = $u $upstream_http_x\nreturn = 200 x' "without auth_request" "auth_request_set without auth_request"
bad '[location /x/]\nauth_request = /a\nauth_request_set = user x\nreturn = 200 x' "name value" "auth_request_set needs a \$name"
! grep -q "exited, respawning" "$S/server.log" && pass "no worker crashed" || fail "crash"
[ $FAILS -eq 0 ] && echo "All auth_request tests passed!" || { echo "$FAILS failure(s)"; exit 1; }
