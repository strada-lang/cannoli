#!/bin/bash
# CGI scripts in a location (cgi = on): the environment, request bodies,
# PATH_INFO, Status/Location headers, large output, timeouts, scripts that
# fail, the security checks (outside the root, symlinks, hidden paths,
# non-executable and world-writable files, header spoofing), cgi_extensions
# with static fallback, no inheritance, configuration errors; classic and
# loop workers.
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="${BIN:-$ROOT/cannoli}"
for tool in curl python3 htpasswd; do command -v $tool >/dev/null || { echo "SKIP: $tool not installed"; exit 0; }; done
[ "$(id -u)" = 0 ] && { echo "SKIP: CGI scripts are not run as root"; exit 0; }
P=$(( 20000 + RANDOM % 15000 ))
S="$(mktemp -d)"
stop() { for pid in $(ss -ltnpH "sport = :$1" 2>/dev/null | grep -o "pid=[0-9]*" | cut -d= -f2 | sort -u); do kill -9 "$pid" 2>/dev/null; done; }
cleanup() { stop $P; rm -rf "$S"; }
trap cleanup EXIT
FAILS=0
pass() { echo "  PASS: $*"; }
fail() { echo "  FAIL: $*"; FAILS=$((FAILS+1)); }
mkdir -p "$S/cgi-bin/sub" "$S/cgi-bin/idx" "$S/cgi-bin/.hidden" "$S/site/app" "$S/outside" "$S/ww"
htpasswd -bc "$S/pw" alice secret >/dev/null 2>&1

cat > "$S/cgi-bin/env.cgi" <<'SH'
#!/bin/sh
printf 'Content-Type: text/plain\r\n\r\n'
for v in GATEWAY_INTERFACE REQUEST_METHOD SCRIPT_NAME PATH_INFO PATH_TRANSLATED QUERY_STRING CONTENT_LENGTH CONTENT_TYPE REMOTE_USER AUTH_TYPE HTTP_X_TEST HTTP_X_FORWARDED_FOR HTTP_AUTHORIZATION HTTP_PROXY SERVER_PROTOCOL MY_PARAM; do
  eval "printf '%s=%s\n' $v \"\${$v}\""
done
printf 'cwd=%s\n' "$(pwd)"
printf 'nenv=%s\n' "$(env | grep -cv '^_=')"
SH
cat > "$S/cgi-bin/echo.cgi" <<'SH'
#!/bin/sh
printf 'Content-Type: application/octet-stream\r\n\r\n'
cat
SH
cat > "$S/cgi-bin/status.cgi" <<'SH'
#!/bin/sh
printf 'Status: 418 Teapot\r\nX-From: script\r\nSet-Cookie: a=1\r\nSet-Cookie: b=2\r\n\r\nshort and stout'
SH
cat > "$S/cgi-bin/redirect.cgi" <<'SH'
#!/bin/sh
printf 'Location: https://example.org/elsewhere\r\n\r\n'
SH
cat > "$S/cgi-bin/big.cgi" <<'SH'
#!/bin/sh
printf 'Content-Type: application/octet-stream\r\n\r\n'
head -c 3000000 /dev/zero | tr '\0' 'x'
SH
cat > "$S/cgi-bin/slow.cgi" <<'SH'
#!/bin/sh
sleep 30
printf 'Content-Type: text/plain\r\n\r\nlate'
SH
cat > "$S/cgi-bin/noheader.cgi" <<'SH'
#!/bin/sh
echo "oops, no header"
exit 3
SH
cat > "$S/cgi-bin/noread.cgi" <<'SH'
#!/bin/sh
printf 'Content-Type: text/plain\r\n\r\nignored the body'
SH
cat > "$S/cgi-bin/sub/index.cgi" <<'SH'
#!/bin/sh
printf 'Content-Type: text/plain\r\n\r\nindex script'
SH
cp "$S/cgi-bin/sub/index.cgi" "$S/cgi-bin/idx/index.cgi" 2>/dev/null
cat > "$S/cgi-bin/.hidden/x.cgi" <<'SH'
#!/bin/sh
printf 'Content-Type: text/plain\r\n\r\nhidden ran'
SH
printf '#!/bin/sh\nprintf "Content-Type: text/plain\\r\\n\\r\\nnot executable ran"\n' > "$S/cgi-bin/noexec.cgi"
printf '#!/bin/sh\nprintf "Content-Type: text/plain\\r\\n\\r\\noutside ran"\n' > "$S/outside/evil.cgi"
printf '#!/bin/sh\nprintf "Content-Type: text/plain\\r\\n\\r\\nww ran"\n' > "$S/cgi-bin/ww.cgi"
cp "$S/cgi-bin/env.cgi" "$S/site/app/hello.py"
printf '<p>static page</p>\n' > "$S/site/app/page.html"
printf '#!/bin/sh\necho should not run\n' > "$S/site/app/notascript.txt"
cp "$S/cgi-bin/sub/index.cgi" "$S/cgi-bin/idx/index.cgi"
chmod 755 "$S"/cgi-bin/*.cgi "$S/cgi-bin/sub/index.cgi" "$S/cgi-bin/idx/index.cgi" "$S/cgi-bin/.hidden/x.cgi" "$S/outside/evil.cgi" "$S/site/app/hello.py" "$S/site/app/notascript.txt"
chmod 644 "$S/cgi-bin/noexec.cgi"
chmod 777 "$S/cgi-bin/ww.cgi"
ln -s "$S/outside/evil.cgi" "$S/cgi-bin/link.cgi"
cat > "$S/cgi-bin/py.cgi" <<'PY'
#!/usr/bin/env python3
import os, sys
n = int(os.environ.get("CONTENT_LENGTH") or 0)
data = sys.stdin.buffer.read(n)
sys.stdout.write("Content-Type: text/plain\r\n\r\n")
sys.stdout.write("read %d bytes, path %s" % (len(data), os.environ.get("PATH")))
PY
chmod 755 "$S/cgi-bin/py.cgi"

for mode in classic loop; do
  echo "$mode workers"
  cat > "$S/c.conf" <<CONF
[server]
host = 127.0.0.1
port = $P
workers = 2
loop_workers = $([ $mode = loop ] && echo 1 || echo 0)
body_spool_size = 100000
body_in_memory = $([ $mode = loop ] && echo 0 || echo 1)

[location /cgi-bin/]
alias = $S/cgi-bin/
cgi = on
cgi_index = index.cgi
cgi_timeout = 2s
cgi_param = MY_PARAM from-config

[location /cgi-bin/ > /cgi-bin/sub/]
add_header = X-Nested 1

[location /private/]
alias = $S/cgi-bin/
cgi = on
auth_basic = Private
auth_basic_user_file = $S/pw

[location /site/]
root = $S
cgi = on
cgi_extensions = py cgi

[location /plain/]
alias = $S/cgi-bin/
CONF
  OUT=$("$BIN" -t -c "$S/c.conf" 2>&1); echo "$OUT" | grep -q "is valid" || fail "-t: $OUT"
  "$BIN" -c "$S/c.conf" > "$S/$mode.log" 2>&1 &
  disown
  for _ in $(seq 1 80); do curl -s -o /dev/null "http://127.0.0.1:$P/plain/env.cgi" && break; sleep 0.1; done
  U="http://127.0.0.1:$P"
  E=$(curl -s -m 5 -H 'X-Test: hi' -H 'X_Forwarded_For: 6.6.6.6' -H 'Proxy: http://evil:1' -H 'Authorization: Basic Zm9vOmJhcg==' "$U/cgi-bin/env.cgi/extra/path?q=1&r=2")
  echo "$E" | grep -qx "GATEWAY_INTERFACE=CGI/1.1" && echo "$E" | grep -qx "REQUEST_METHOD=GET" && echo "$E" | grep -qx "QUERY_STRING=q=1&r=2" \
    && pass "a script runs with the CGI environment" || fail "env: $E / $(tail -3 "$S/$mode.log")"
  echo "$E" | grep -qx "SCRIPT_NAME=/cgi-bin/env.cgi" && echo "$E" | grep -qx "PATH_INFO=/extra/path" && echo "$E" | grep -qx "PATH_TRANSLATED=$S/cgi-bin/extra/path" \
    && pass "SCRIPT_NAME, PATH_INFO and PATH_TRANSLATED" || fail "paths: $(echo "$E" | grep -E 'SCRIPT_NAME|PATH_')"
  echo "$E" | grep -qx "HTTP_X_TEST=hi" && pass "request headers as HTTP_*" || fail "HTTP_X_TEST: $(echo "$E" | grep HTTP_X_TEST)"
  echo "$E" | grep -qx "HTTP_X_FORWARDED_FOR=" && echo "$E" | grep -qx "HTTP_PROXY=" && echo "$E" | grep -qx "HTTP_AUTHORIZATION=" \
    && pass "no spoofed (underscore) headers, no HTTP_PROXY, no Authorization" || fail "spoofing: $(echo "$E" | grep -E 'FORWARDED|PROXY|AUTHORIZATION')"
  echo "$E" | grep -qx "MY_PARAM=from-config" && echo "$E" | grep -qx "cwd=$S/cgi-bin" && pass "cgi_param, and the script's directory as its working directory" || fail "param/cwd: $(echo "$E" | grep -E 'MY_PARAM|cwd')"
  [ "$(echo "$E" | grep '^nenv=' | cut -d= -f2)" -lt 40 ] && ! echo "$E" | grep -q "^HOME=\|CANNOLI" && pass "only the CGI environment ($(echo "$E" | grep '^nenv=' | cut -d= -f2) variables)" || fail "environment leak: $(echo "$E" | grep nenv)"
  head -c 300000 /dev/urandom > "$S/blob"
  [ "$(curl -s -m 10 --data-binary @"$S/blob" -H 'Content-Type: application/x-test' "$U/cgi-bin/echo.cgi" | cmp - "$S/blob" && echo same)" = same ] && pass "a 300 KB request body reaches the script's stdin$([ $mode = loop ] && echo ' (from the spool file)')" || fail "body"
  [ "$(curl -s -m 10 --data-binary @"$S/blob" "$U/cgi-bin/py.cgi")" = "read 300000 bytes, path /usr/local/bin:/usr/bin:/bin" ] && pass "CONTENT_LENGTH and a clean PATH (python script)" || fail "py: $(curl -s -m 10 --data-binary @"$S/blob" "$U/cgi-bin/py.cgi")"
  [ "$(curl -s -m 10 -o /dev/null -w '%{http_code}' --data-binary @"$S/blob" "$U/cgi-bin/noread.cgi")" = 200 ] && pass "a script that ignores its input still answers" || fail "noread"
  H=$(curl -s -m 5 -D - "$U/cgi-bin/status.cgi" | tr -d '\r')
  echo "$H" | head -1 | grep -q " 418" && echo "$H" | grep -q "^X-From: script" && [ "$(echo "$H" | grep -ci '^set-cookie')" = 2 ] && echo "$H" | grep -q "short and stout" \
    && pass "Status:, headers and repeated Set-Cookie from the script" || fail "status: $(echo "$H" | head -3 | tr '\n' '|')"
  H=$(curl -s -m 5 -D - -o /dev/null "$U/cgi-bin/redirect.cgi" | tr -d '\r')
  echo "$H" | head -1 | grep -q " 302" && echo "$H" | grep -q "^Location: https://example.org/elsewhere" && pass "Location: gives a redirect" || fail "redirect: $(echo "$H" | head -2)"
  [ "$(curl -s -m 20 "$U/cgi-bin/big.cgi" | wc -c)" = 3000000 ] && pass "3 MB of output (streamed)" || fail "big: $(curl -s -m 20 "$U/cgi-bin/big.cgi" | wc -c)"
  [ "$(curl -s -m 5 "$U/cgi-bin/idx/")" = "index script" ] && pass "cgi_index for a directory" || fail "index: $(curl -s -m 5 "$U/cgi-bin/idx/" | head -c 100)"
  T0=$(date +%s)
  C=$(curl -s -m 10 -o /dev/null -w '%{http_code}' "$U/cgi-bin/slow.cgi")
  [ "$C" = 504 ] && [ $(( $(date +%s) - T0 )) -le 5 ] && pass "cgi_timeout: 504, and the script is killed" || fail "timeout: $C after $(( $(date +%s) - T0 ))s"
  sleep 0.3
  ! pgrep -f "$S/cgi-bin/slow.cgi" >/dev/null && ! pgrep -f "sleep 30" -P 1 >/dev/null && pass "nothing of the timed-out script is left running" || fail "leftover: $(pgrep -af 'slow.cgi|sleep 30')"
  [ "$(curl -s -m 5 -o /dev/null -w '%{http_code}' "$U/cgi-bin/noheader.cgi")" = 500 ] && grep -q "noheader.cgi" "$S/$mode.log" && pass "a script without a header: 500, logged" || fail "noheader"
  for t in "noexec.cgi:403:not executable" "link.cgi:403:outside the root" ".hidden/x.cgi:403:hidden" "ww.cgi:403:world-writable" "missing.cgi:404:"; do
    f=${t%%:*}; rest=${t#*:}; want=${rest%%:*}; why=${rest#*:}
    C=$(curl -s -m 5 -o "$S/out" -w '%{http_code}' "$U/cgi-bin/$f")
    [ "$C" = "$want" ] && ! grep -q "ran" "$S/out" && { [ -z "$why" ] || grep -q "$why" "$S/$mode.log"; } && pass "refused: $f ($want${why:+, $why})" || fail "$f: $C $(cat "$S/out" | head -c 80)"
  done
  [ "$(curl -s -m 5 -o /dev/null -w '%{http_code}' "$U/cgi-bin/../outside/evil.cgi")" != 200 ] && [ "$(curl -s -m 5 --path-as-is "$U/cgi-bin/%2e%2e/outside/evil.cgi")" != "outside ran" ] && pass "no way out of the root with .. " || fail "dotdot"
  [ "$(curl -s -m 5 -o /dev/null -w '%{http_code}' "$U/private/env.cgi")" = 401 ] && curl -s -m 5 -u alice:secret "$U/private/env.cgi" | grep -qx "REMOTE_USER=alice" \
    && curl -s -m 5 -u alice:secret "$U/private/env.cgi" | grep -qx "AUTH_TYPE=Basic" && pass "auth_basic in front; REMOTE_USER and AUTH_TYPE" || fail "auth"
  curl -s -m 5 "$U/site/app/hello.py" | grep -qx "GATEWAY_INTERFACE=CGI/1.1" && pass "cgi_extensions: a .py file runs" || fail "ext run"
  [ "$(curl -s -m 5 "$U/site/app/page.html")" = "<p>static page</p>" ] && [ "$(curl -s -m 5 "$U/site/app/notascript.txt")" = "$(cat "$S/site/app/notascript.txt")" ] \
    && pass "cgi_extensions: other files are served as files, not run" || fail "ext static: $(curl -s -m 5 "$U/site/app/notascript.txt")"
  [ "$(curl -s -m 5 "$U/plain/env.cgi")" = "$(cat "$S/cgi-bin/env.cgi")" ] && pass "without cgi = on a script is just a file" || fail "plain: $(curl -s -m 5 "$U/plain/env.cgi" | head -2)"
  H=$(curl -s -m 5 -D - "$U/cgi-bin/sub/index.cgi" | tr -d '\r')
  echo "$H" | grep -qi "^x-nested: 1" && ! echo "$H" | grep -q "index script" && pass "a nested location does not inherit cgi = on (nor alias): the script does not run" || fail "nested inherits: $(echo "$H" | tail -1)"
  ! grep -q "exited, respawning" "$S/$mode.log" && pass "no worker crashed" || fail "crash"
  stop $P
done

echo "configuration errors"
bad() {
  printf '[server]\nport = %s\n%b\n' $P "$1" > "$S/bad.conf"
  OUT=$("$BIN" -t -c "$S/bad.conf" 2>&1)
  echo "$OUT" | grep -q "$2" && pass "$3" || fail "$3: $OUT"
}
bad '[location /x/]\ncgi = on' "needs root or alias" "cgi without root or alias"
bad "[location /x/]\nalias = $S/cgi-bin/\ncgi = on\nproxy_pass = http://127.0.0.1:9" "exclude each other" "cgi with another handler"
bad "[location /x/]\nalias = $S/cgi-bin/\ncgi_timeout = 5s" "without cgi = on" "cgi settings without cgi = on"

[ $FAILS -eq 0 ] && echo "All CGI script tests passed!" || { echo "$FAILS failure(s)"; exit 1; }
