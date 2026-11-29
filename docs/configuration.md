# Cannoli configuration

Cannoli reads one INI-style file, given with `-c FILE` (or `--config FILE`).
Everything in it is optional: with no file at all, Cannoli listens on port
8080 with five workers and hands every request to the application.

```sh
cannoli -c /etc/cannoli/cannoli.conf          # run with it
cannoli -t -c /etc/cannoli/cannoli.conf       # check it and exit (0 = valid)
kill -HUP $(cat /run/cannoli.pid)             # reload it while running
```

Contents:

1. [The file format](#1-the-file-format)
2. [How a request is dispatched](#2-how-a-request-is-dispatched)
3. [Server sections](#3-server-sections): `[server]` `[ssl]` `[headers]` `[log]` `[static]` `[app]` `[library]` `[fastcgi]` `[cgi]` `[admin]`
4. [Routing and proxy sections](#4-routing-and-proxy-sections): `[vhost]` `[location]` `[upstream]` `[cache]` `[limit_req_zone]` `[map]` `[geo]` `[stream]`
5. [Variables](#5-variables)
6. [Reloading](#6-reloading)
7. [Complete examples](#7-complete-examples)
8. [Differences from nginx](#8-differences-from-nginx)

---

## 1. The file format

```ini
# a comment
[server]
port = 8080            # a comment after a value
workers = 4

[location /api/]       # a section with an argument
proxy_pass = http://127.0.0.1:9000
allow 10.0.0.0/8       # directives may also be written nginx style
deny all
```

- **Keys and section names are lowercase** (`[server]`, `port`).
- **Values** run to the end of the line. A `#` starts a comment at the
  start of a line, or after whitespace following a value. A `#` inside a
  value (`a#b`, a password hash, a URL fragment) is kept, and a quoted
  value is taken verbatim. The first `=` on a line separates key and value,
  so values may contain `=` (`limit_req = zone=api burst=20`).
- **Booleans**: `1`/`0`, `true`/`false`, `yes`/`no`, `on`/`off`.
- **Durations** (in `[location]`, `[upstream]`, `[cache]`, `[stream]`):
  `500ms`, `30s`, `5m`, `2h`, `7d`; a bare number is seconds. The
  `[server]` timeouts are plain seconds.
- **Sizes**: bytes, or with a `K`, `M` or `G` suffix where noted
  (`log.rotate_size = 50M`, `client_max_body_size = 20M`,
  `[cache] max_size = 1G`).
- **Two kinds of section.** A section without an argument (`[server]`,
  `[ssl]`, `[log]`, ...) is a set of settings: a key given twice keeps its
  last value. A section with an argument (`[location /api/]`,
  `[vhost example.com]`, `[upstream backend]`, ...) is an ordered block,
  like an nginx block. Its keys may repeat (`allow`, `server`,
  `add_header`, `rewrite`, ...) and their order matters, and the order of
  the blocks in the file matters too (regex locations are tried in file
  order).
- **Bare directives**: inside a block, a line without `=` is read as
  `name value` (`deny all`, `least_conn`). The line must contain no `=`
  at all, not even in a comment after it: the first `=` always splits key
  and value.
- **Command-line options win.** `-p`, `-h`, `-w`, `--ssl` (and
  `--ssl-cert`/`--ssl-key`), `--http2`, `--http3`, `--static`, `--listing`,
  `--fastcgi`, `--socket`, `--cgi`, `--no-keep-alive` and `-l` override the
  file, wherever they appear on the command line.
- **Checking.** `cannoli -t -c FILE` reports every problem it finds (bad
  values, unknown sections and directives, bad regexes, locations that
  name missing zones, caches or upstreams, unreadable certificates and
  password files), with file and line numbers, and exits 1. The server
  runs the same checks at startup and on every reload.

---

## 2. How a request is dispatched

Each request goes through the same steps, in this order. The first step
that produces a response ends the request; everything after it is skipped.

```
 request
   │
   ├─ 1. health check        server.health_path            → 200 JSON
   ├─ 2. client rate limit   server.rate_limit             → 429
   ├─ 3. client certificate  ssl.verify_client = on        → 400 without a verified one
   │     admin endpoint      [admin]                       → status / metrics
   ├─ 4. vhost + location    [vhost], [location]  (§2.1–2.3)
   │      ├─ internal (outside requests)                   → 404
   │      ├─ allow / deny                                  → 403
   │      ├─ client certificate rules                      → 403
   │      ├─ auth_basic                                    → 401
   │      ├─ auth_request (a subrequest decides)           → 401 / 403 / 500
   │      ├─ client_max_body_size                          → 413
   │      ├─ limit_req                                     → 503 (or limit_req_status)
   │      ├─ rewrite             → redirect, or search the locations again
   │      ├─ return                                        → that response
   │      ├─ try_files guard (before proxy_pass / fastcgi_pass)
   │      └─ handler: proxy_pass │ fastcgi_pass │ library │ cgi │ root/alias
   │         (no handler: the request goes on, possibly rewritten)
   ├─ 5. prefix libraries    [library] /prefix = lib.so
   ├─ 6. libraries           [app] library = a.so, b.strada   (in order; the first that answers)
   ├─ 7. the router          the application's own routes, or --static / [static] root
   └─ 8. 404
   │
   └─ on the way out: the location's add_header and compress, the
      [headers] defaults, Date, X-Request-Id, Server
```

Steps 4.x only exist when the file has `[vhost]` or `[location]`
sections. Without them a request goes from step 3 straight to the
libraries and the router. A location that matches but has no handler
(only access rules, headers, limits, or rewrites) applies those and lets
the request through to steps 5 to 7. So `[location /admin/]` with
`allow`/`deny` and `auth_basic` protects the application's own `/admin/`
pages without serving anything itself.

`add_header` (and `compress`) of the location that matched apply to every
response the request gets: one the location produced, an error page (403,
401, 429, ...), or one from the application.

### 2.1 Choosing the vhost

The `Host` header (without its port, lowercased) picks the vhost. Names
come from the section's argument and from `names =`:

1. a vhost that lists the host name exactly;
2. otherwise the first vhost (in file order) with a matching wildcard or
   regex name: `*.example.com` (any subdomain), `.example.com` (the domain
   and any subdomain), `~^api\d+\.example\.com$` (a regex);
3. otherwise the vhost marked `default = 1`;
4. otherwise **no vhost**: the request is matched against the global
   locations only (the ones without `host =`).

Unlike nginx there is no implicit "first server block" fallback. Mark
one vhost `default = 1` to get that behaviour. Over TLS the same names
pick the vhost's certificate (SNI), for HTTP/1.1, HTTP/2 and HTTP/3.

### 2.2 Choosing the location

A location is written `[location MODIFIER PATTERN]`:

| Form | Matches |
|------|---------|
| `[location /prefix/]` | paths starting with `/prefix/` |
| `[location = /exact]` | exactly `/exact` |
| `[location ^~ /prefix/]` | paths starting with `/prefix/`; when it is the longest prefix, regexes are not tried |
| `[location ~ REGEX]` | paths matching the regex (case-sensitive) |
| `[location ~* REGEX]` | paths matching the regex, case-insensitively |

Matching is done on the normalised path, without the query string.
Escapes of unreserved characters are decoded, `.` and `..` resolved, and
repeated slashes merged, so `/a/./b`, `/a//b` and `/%61/b` are all `/a/b`.

The search, as in nginx:

1. An exact (`=`) location that equals the path wins at once.
2. Otherwise the **longest matching prefix** is remembered.
3. If that prefix has nested locations, they are searched the same way
   (§2.3).
4. If the longest prefix is `^~`, it wins.
5. Otherwise the **regex locations are tried in file order**, and the
   first that matches wins.
6. Otherwise the remembered longest prefix wins (or no location at all).

With vhosts there are two sets of locations: the vhost's own (those with
`host = NAME`, plus the vhost's catch-all, see §4.1) and the global ones
(no `host =`):

- the **vhost's own locations are searched first**, and if one of them
  matches, it is used, even when a global location would be a longer
  prefix;
- otherwise the **global locations** are searched. One found this way
  still inherits the vhost's access rules, auth, limits, headers, `root`
  and `index` (unless it sets its own);
- if neither matches, the vhost's catch-all applies.

Worked example (each result below was checked against a running server):

```ini
[location /]
add_header = X-Loc root
[location /img/]
root = /srv/www
[location ~* \.(png|jpg)$]
return = 200 regex-image
[location ^~ /assets/]
return = 200 assets
[location ~ \.css$]
return = 200 css
[location = /exact]
return = 200 exact
[location /exact]
return = 200 exact-prefix

[vhost site.test]
add_header = X-Vhost site
[location /a/]
host = site.test
return = 200 site-a
[location /a/b/]
return = 200 global-ab
```

| Request | Location | Why |
|---------|----------|-----|
| `/img/a.png` | `~* \.(png\|jpg)$` | `/img/` is the longest prefix, but a regex matches and regexes win over plain prefixes |
| `/assets/x.css` | `^~ /assets/` | `^~` stops the regex search, so `~ \.css$` is never tried |
| `/other/x.css` | `~ \.css$` | longest prefix is `/`, then the regex matches |
| `/exact` | `= /exact` | exact match wins outright |
| `/exactly` | `/exact` | the exact location only matches `/exact` itself |
| `/hello` | `/` | only the root prefix matches; no handler, so the application answers, with `X-Loc: root` added |
| `/a/b/c`, Host `site.test` | `/a/` (site.test) | the vhost's own location is used before the longer global `/a/b/` |
| `/a/b/c`, Host `other.test` | `/a/b/` | no vhost matches and there is no `default = 1`, so only global locations count |

### 2.3 Nested locations

nginx's `location` inside a `location` is written by naming the outer
location(s), separated by ` > `:

```ini
[location /api/]
allow = 10.0.0.0/8
deny = all
add_header = X-Api 1

[location /api/ > /api/admin/]
auth_basic = Admin
auth_basic_user_file = /etc/cannoli/htpasswd

[location /api/ > /api/admin/ > = /api/admin/ping]
auth_basic = off                       # monitoring needs no password

[location /api/ > ~ \.json$]
add_header = Content-Type application/json
```

- The outer location must appear earlier in the file. Name it as it was
  written, except that `^~` may be left out (`[location /static/ > ...]`
  for `[location ^~ /static/]`).
- When an outer location is the longest prefix, its nested locations are
  searched (exact, longest nested prefix, then nested regexes) **before
  the regexes at the outer level**. So `/api/list.json` uses
  `/api/ > ~ \.json$` even if a top-level `[location ~ \.json$]` exists.
- A nested location **inherits** the outer one's `allow`/`deny`, auth,
  `limit_req`, `add_header`, `root` and `index`. Setting one of these in
  the nested location replaces it; `auth_basic = off` removes inherited
  authentication. Handlers (`proxy_pass`, `return`, `library`, ...) are
  not inherited.
- Nested locations go wherever the outer one goes. Put `host =` on the
  outermost location only.
- A nested prefix (or exact) location must lie inside the outer prefix,
  and nothing can be nested in an exact (`=`) location. Both are
  configuration errors.
- **A pitfall, as in nginx:** a regex nested in `/api/` also covers
  `/api/admin/x.json`, ahead of `/api/admin/`'s settings, so that request
  is *not* asked for the admin password. Nest the regex inside
  `/api/admin/` too, or put the auth on `/api/`.

### 2.4 Inside the location

Once a location is chosen, its directives run in this order:

1. **`internal = on`**: a request from outside gets 404 (subrequests
   and internal redirects pass).
2. **`allow` / `deny`** in order, first match wins (`deny = all` at the
   end). No match allows. On failure: 403.
3. **`require_client_cert`**, **`client_cert_subject`**,
   **`client_cert_issuer`** (§4.2.2): 403 without a matching verified
   client certificate.
4. **`auth_basic`** against `auth_basic_user_file`. On failure: 401 with
   `WWW-Authenticate`. The user is `$remote_user`.
5. **`auth_request`** (§4.2.3): the auth subrequest's answer allows the
   request, or turns it into a 401, 403 or 500.
6. **`client_max_body_size`**: 413 when the body is larger.
7. **`limit_req`** (each one listed): over the burst, 503 (or
   `limit_req_status`).
8. **`rewrite`**, in order. A rewrite to `http://...` / `https://...`, or
   with `redirect` / `permanent`, answers with a 302 / 301. Otherwise the
   path is replaced, and after the rewrites:
   - no flag, or `last`: **the vhost and location search starts again**
     with the new path, and the new location's checks run (steps 2–7
     again);
   - `break`: rewriting stops and the request stays in this location
     with the new path.

   The query string is kept, and appended to one in the replacement,
   unless the replacement ends in `?`. At most 10 rounds of searching
   again are allowed per request; a loop gives a 500.
9. **`return`**: answers with that status. For 301, 302, 303, 307 and 308
   the text is the `Location`. Variables work: `return = 301
   https://$host$request_uri`.
10. **`try_files`**, then the **handler**: `proxy_pass`, `fastcgi_pass`,
   `library`, CGI scripts (`cgi = on`), or static files from `root` /
   `alias`. With no handler the
   request leaves the pipeline (step 5 of the overview).

Note the difference from nginx: rewrites run *after* access, auth and
rate limits, and a rewritten request is checked again in its new
location.

`try_files` tries each value but the last as a file under `root` (or
`alias`) and serves the first that exists. The last value is the
fallback. `=404` (any status) answers with that status. A URI searches
the locations again with it, keeping the query string:

```ini
[location /]
root = /srv/app/public
try_files = $uri $uri/index.html /index.html     # single-page app
```

In front of `proxy_pass` / `fastcgi_pass`, `try_files` is a guard: the
file must exist (`try_files = $uri =404` before handing `.php` files to
PHP-FPM), and its name becomes `$uri`.

---

## 3. Server sections

### `[server]`

| Key | Default | |
|-----|---------|---|
| `host` | `::` | Address to bind (`::` is IPv4 and IPv6, `0.0.0.0`, `127.0.0.1`, `::1`, a literal address). Also used by the TLS and HTTP/3 listeners |
| `port` | `8080` | HTTP port |
| `workers` | `5` | Worker processes |
| `loop_workers` | `false` | Event-loop workers: each runs many connections as green tasks, so slow clients and long-lived connections do not hold a whole process |
| `loop_acceptors` | `2` | Accept tasks per loop worker |
| `max_requests` | `1000` | Recycle a worker after this many requests (0: never) |
| `backlog` | `128` | Listen backlog |
| `timeout` | `30` | Seconds of silence allowed while reading a request |
| `header_timeout` | `20` | The whole header block (and a TLS handshake) must arrive within this |
| `body_min_rate` | `1024` | After `timeout` seconds, a body must average at least this many bytes/s (0: off) |
| `write_timeout` | = `timeout` | A response write that makes no progress for this long is dropped |
| `keep_alive` | `true` | Persistent connections |
| `keep_alive_timeout` | `2` | Idle seconds between requests on a kept-alive connection |
| `keep_alive_requests` | `100` | Requests per connection before it is closed (0: no limit) |
| `handler_timeout` | `60` | A worker whose handler makes no progress for this long is killed and replaced (0: never). In a loop worker it watches the event loop |
| `shutdown_timeout` | `10` | Seconds a stopping (SIGTERM) or retiring (SIGHUP) worker gets before SIGKILL |
| `max_body_size` | `10485760` | Largest request body (bytes), 413 above it. `client_max_body_size` can lower it per location |
| `max_header_size` | `8192` | Largest header block (bytes), 431 above it |
| `body_spool_size` | `1048576` | Bodies larger than this are received into a temporary file, not memory (0: never) |
| `body_spool_dir` | `$TMPDIR` or `/tmp` | Where |
| `body_in_memory` | `true` | `false`: a spooled body is handed to the handler as a file (`$c->body_file()`) |
| `sendfile` | `true` | Static files over plain HTTP go out with `sendfile(2)` |
| `aio` | `false` | Loop workers read large static files on helper threads |
| `http2` | `false` | HTTP/2 on the TLS port (ALPN `h2`); needs a build with nghttp2 |
| `http2_cleartext` | `false` | Also HTTP/2 without TLS, with prior knowledge (h2c) |
| `http3` | `false` | HTTP/3 (QUIC) on the TLS port over UDP; needs `[ssl]` and a build with HTTP/3 |
| `http3_workers` | `1` | QUIC processes |
| `pid_file` | | Write the master's PID here |
| `user`, `group` | | Drop to this user/group after binding ports and loading keys (when started as root) |
| `trusted_proxies` | | Addresses/networks whose `X-Forwarded-For`, `X-Forwarded-Proto`, `X-Real-IP` and `X-Request-Id` are believed |
| `request_id` | `true` | Send `X-Request-Id` (generated, or a trusted proxy's) |
| `tokens` | `true` | Send `Server: Cannoli/1.0` |
| `health_path` | | A path (e.g. `/healthz`) answered with 200 and a JSON summary before anything else |
| `rate_limit` | `0` | Requests per `rate_limit_window` per client address, across all workers (0: off); 429 above it |
| `rate_limit_window` | `1` | Seconds |
| `max_connections_per_ip` | `0` | Concurrent connections per client address (0: no limit) |
| `http` | `true` | `false`: no listener at all, only the ticker processes |
| `tick_interval` | `30` | Seconds between `cannoli_tick()` calls in the ticker (0: no ticker) |
| `tick_max` | `1000` | Ticks before the ticker process is replaced |
| `tickers` | `1` | Ticker processes |

### `[ssl]`

| Key | Default | |
|-----|---------|---|
| `enabled` | `false` | An HTTPS listener (also `--ssl`) |
| `port` | `443` | Its port (HTTP/3 uses the same number over UDP) |
| `cert`, `key` | | PEM certificate (the full chain, e.g. `fullchain.pem`) and key. Vhosts can have their own (§4.1) |
| `only` | `false` | No plain HTTP listener |
| `min_version` | `1.2` | `1.2` or `1.3` |
| `ciphers` | ECDHE + AES-GCM / ChaCha20 | TLS 1.2 cipher list (OpenSSL syntax) |
| `ciphersuites` | OpenSSL's | TLS 1.3 suites |
| `ocsp_response` | | A DER OCSP response file to staple |
| `verify_client` | `off` | Client certificates (§4.2.2): `optional` asks for one and verifies it, and locations decide; `on` also refuses every HTTPS request without a verified one (400). Also over HTTP/2 and HTTP/3 |
| `client_ca` | | PEM file with the CAs that sign client certificates (required with `verify_client`) |
| `client_crl` | | PEM file with certificate revocation lists. Every CA in a chain then needs a CRL |
| `verify_depth` | `1` | How many intermediate CAs a client chain may have |

### `[headers]`

Default response headers: each `Name = value` is added to every response
that does not set that header itself.

```ini
[headers]
X-Content-Type-Options = nosniff
Strict-Transport-Security = max-age=31536000
```

With HTTP/3 on, `Alt-Svc` is added here automatically (set it yourself to
override).

### `[log]`

| Key | Default | |
|-----|---------|---|
| `level` | `info` | `error`, `warn`, `info` or `debug` |
| `error_file` | | Error log file (errors also go to stderr) |
| `access_file` | | Access log file. Without one, access lines are only printed with `--debug` or `to_stdout = 1` |
| `to_stdout` | `0` | `1`: access lines to stdout too (what `--debug` sets) |
| `format` | Combined Log Format + duration | Access log line with variables (§5): `'$remote_addr "$request" $status $body_bytes_sent $request_time'` |
| `rotate_size` | `0` | Rotate a file when it reaches this size (`50M`; 0: off) |
| `rotate_keep` | `5` | Rotated files kept |

### `[static]`

Static-file-server mode: with `root` set (or `--static DIR`), every
request is served from that directory. For static files alongside an
application, use a `[location]` with `root` or `alias` instead.

| Key | Default | |
|-----|---------|---|
| `root` | | The directory |
| `listing` | `false` | Directory listings |
| `cache_max_age` | `0` | `Cache-Control: public, max-age=N` |
| `gzip` | `true` | Compress text files on the fly (256 B to 1 MB) |
| `precompressed` | `true` | Serve `file.br` / `file.gz` next to a file when the client accepts it |

### `[app]`

| Key | Default | |
|-----|---------|---|
| `library` | | Handler libraries, comma-separated (also `-l`): compiled `.so` files, or `.strada` scripts run in the built-in interpreter. Each request is offered to them in order until one answers |
| `library_prefixes` | `false` | The old library interface (a returned string may start with `STATUS:` / `REDIRECT:` / `RESPONSE:`) |

### `[library]`

Libraries for path prefixes: `/prefix = lib.so[:options]`. A request
under the prefix goes to that library, with the rest of the path as
`$c->path_info()`. These are tried before `[app] library`.

```ini
[library]
/api = /srv/app/api.so
/admin = /srv/app/admin.strada
```

A `library =` directive in a `[location]` does the same, behind that
location's access rules.

### `[fastcgi]` and `[cgi]`

| Key | Default | |
|-----|---------|---|
| `fastcgi.enabled` | `false` | Serve FastCGI instead of HTTP (behind nginx or Apache; also `--fastcgi`) |
| `fastcgi.socket` | `127.0.0.1:9000` | `host:port` or `unix:/path` (also `--socket`) |
| `fastcgi.socket_mode` | `0660` | Permissions of a Unix socket |
| `cgi.enabled` | `false` | Serve one request as a CGI program (also `--cgi`; automatic when `GATEWAY_INTERFACE` is set) |

To *send* requests to a FastCGI server such as PHP-FPM, use
`fastcgi_pass` in a `[location]`.

### `[admin]`

| Key | Default | |
|-----|---------|---|
| `enabled` | `false` | The admin endpoint |
| `path` | `/__admin` | `PATH` (status JSON), `PATH/metrics` (Prometheus text), `PATH/kill` (recycle this worker) |
| `allowed_ips` | `127.0.0.1, ::1` | Who may use it, by connection address (forwarded headers are never trusted here) |

---

## 4. Routing and proxy sections

### 4.1 `[vhost NAME ...]`

```ini
[vhost example.com www.example.com]
names = *.example.org            # more names (also "server_name")
default = 1                      # for requests no other vhost names
cert = /etc/ssl/example.pem      # this vhost's certificate (SNI)
key = /etc/ssl/example.key
ocsp_response = /etc/ssl/example.ocsp.der
add_header = Strict-Transport-Security max-age=31536000
allow = 0.0.0.0/0
```

Besides `names`, `default`, `cert`, `key` and `ocsp_response`, a vhost
takes any `[location]` directive (§4.2). Those form the vhost's
**catch-all**, used for its requests when no location matches. They are
also the defaults its locations inherit (`allow`/`deny`, auth,
`limit_req`, `add_header`, `root`, `index`). A location belongs to a
vhost with `host = NAME` (several names: several vhosts).

### 4.2 `[location ...]` directives

| Directive | |
|-----------|---|
| `host = NAME [NAME...]` | This location belongs to these vhosts (otherwise it is global) |
| `allow = ADDR/NET`, `deny = ADDR/NET \| all` | Access rules, in order, first match wins; IPv4 and IPv6 |
| `auth_basic = REALM \| off` | Basic authentication |
| `auth_basic_user_file = FILE` | htpasswd file: `$apr1$`, `{SHA}`, and (with libcrypt) bcrypt `$2y$` and `$5$` / `$6$` |
| `limit_req = zone=NAME [burst=N] [nodelay]` | Leaky-bucket limit from a `[limit_req_zone]`, shared by all workers. Within the burst, loop workers delay requests to the zone's rate; classic workers pass them at once. Over the burst: 503 |
| `limit_req_status = CODE` | Status for limited requests |
| `client_max_body_size = SIZE` | Body limit for this location (`20M`) |
| `rewrite = REGEX REPLACEMENT [last\|break\|redirect\|permanent]` | Rewrite the path, or redirect (§2.4); `$1`..`$9` are the regex's groups |
| `return = CODE [TEXT \| URL]` | Answer directly |
| `root = DIR` | Serve files: `DIR` + the request path |
| `alias = DIR` | Serve files: `DIR` + the path after the location's prefix |
| `index = FILE [FILE...]` | Directory index files (default `index.html index.htm`). A directory request whose index file exists is searched again as that file's URI, as in nginx, so `index.php` reaches a PHP location instead of being sent as a file |
| `autoindex = on` | Directory listings |
| `try_files = A B ... FALLBACK` | Serve the first file that exists, else the fallback (§2.4) |
| `expires = TIME` | `Cache-Control: max-age` for files served here |
| `compress = on` | Brotli (when built in) or gzip for text responses the client accepts |
| `add_header = NAME VALUE` | Add a header to every response for this location (variables allowed) |
| `library = FILE[:options]` | A handler library (`.so` or `.strada`) for this location. Its `$c->path_info()` is the path after the prefix |
| `proxy_pass = TARGET` | Reverse proxy (below) |
| `proxy_set_header = NAME VALUE` | Set a request header for the upstream; `NAME` alone (or `NAME ""`) removes it |
| `proxy_http_version = 1.0 \| 1.1` | The HTTP version of requests to the upstream (default 1.1; WebSocket upgrades always use 1.1) |
| `proxy_hide_header = NAME` | Drop a header from the upstream's response |
| `proxy_connect_timeout = TIME` | Default `10s` |
| `proxy_read_timeout = TIME` | Silence allowed from the upstream. Default `60s`; `1h` for WebSocket tunnels |
| `proxy_next_upstream_tries = N` | Peers to try (default: all) |
| `proxy_websocket = off` | Do not tunnel WebSocket upgrades (default on) |
| `proxy_ssl_verify = on` | Verify an `https://` upstream's certificate (off by default, as in nginx) |
| `proxy_ssl_name = NAME` | Name to verify and send as SNI |
| `proxy_ssl_trusted_certificate = FILE` | CA file to verify against (default: the system's) |
| `proxy_cache = NAME` | Cache responses in a `[cache]` |
| `proxy_cache_valid = [CODE...] TIME` | How long to keep responses without their own `max-age` (codes default to 200 301 302; `any`) |
| `proxy_cache_key = STRING` | Default `$scheme$host$request_uri` |
| `proxy_cache_lock = on`, `proxy_cache_lock_timeout = TIME` | One request fills a missing entry, the others wait (default 5 s) |
| `proxy_cache_use_stale = error timeout updating http_500 http_502 http_503 http_504` | Serve an expired entry when the upstream fails, or while it is refreshed |
| `proxy_cache_purge = on` | `PURGE /url` removes the entry. Put it on a host or location that only trusted addresses reach, sharing the cache key with the public one (`allow`/`deny` there apply to every method) |
| `fastcgi_pass = unix:/path \| host:port \| UPSTREAM` | FastCGI client (PHP-FPM) |
| `fastcgi_param = NAME VALUE` | Extra parameters |
| `fastcgi_index = FILE` | For paths ending in `/` (default `index.php`) |
| `fastcgi_read_timeout = TIME` | Default `60s` |
| `require_client_cert = on` | 403 unless the request came with a verified client certificate (§4.2.2) |
| `client_cert_subject = REGEX`, `client_cert_issuer = REGEX` | 403 unless the verified certificate's subject / issuer DN matches |
| `auth_request = URI \| off` | A subrequest to `URI` decides (§4.2.3) |
| `auth_request_set = $NAME VALUE` | Set a variable from the auth answer (`$upstream_http_x_user`) |
| `internal = on` | Only subrequests and internal redirects reach this location |
| `cgi = on` | Run CGI scripts from `root` / `alias` (§4.2.1). Off unless set here; never inherited |
| `cgi_extensions = EXT [EXT...]` | Only files with these extensions run (`cgi py pl`); other files are served as static files |
| `cgi_index = FILE` | Script for a directory request (`index.cgi`) |
| `cgi_timeout = TIME` | Silence allowed from a script before it is killed and the request gets a 504. Default `60s` |
| `cgi_param = NAME VALUE` | An extra environment variable for the scripts (variables allowed) |

**`proxy_pass`** targets:

- `http://NAME` / `https://NAME`, where `NAME` is an `[upstream]`;
- `http://host:port`, `https://host:port`, or `unix:/path/to.sock`;
- with a URI part (`http://backend/v2/`), the location's prefix is
  replaced by it, as in nginx: with `[location /api/]` and
  `proxy_pass = http://backend/v2/`, `/api/users` goes upstream as
  `/v2/users`. Without one, the path is passed unchanged. In a regex
  location the URI part replaces the whole path.

The upstream gets `X-Forwarded-For`, `X-Real-IP`, `X-Forwarded-Proto` and
`X-Forwarded-Host` unless `proxy_set_header` overrides them. Request
bodies are passed on. Large or unknown-length responses are streamed back
over HTTP/1.1, and buffered over HTTP/2 and HTTP/3. A request that fails
to connect moves on to the next peer; one that fails after it was sent is
retried only for GET, HEAD and OPTIONS.

**Caching** stores GET responses: 200, plus the codes `proxy_cache_valid`
lists, never 206 or 304. Responses with `Set-Cookie`, `Cache-Control:
private / no-store / no-cache`, or a `Vary` other than `Accept-Encoding`
are not stored. Requests with `Authorization`, `Range`, `If-None-Match`
or `If-Modified-Since` bypass the cache. The upstream's `s-maxage` /
`max-age` wins over `proxy_cache_valid`. `$upstream_cache_status` is
`HIT`, `MISS`, `EXPIRED`, `STALE`, `UPDATING` or `BYPASS`.

**FastCGI** sends the usual CGI parameters. `SCRIPT_FILENAME` is `root` +
the script path, `DOCUMENT_ROOT` is `root`, and `HTTPS`, `REMOTE_USER` and
`HTTP_*` are passed. Responses over 1 MB are streamed.

### 4.2.1 CGI scripts

A location runs CGI programs (RFC 3875) only when it says `cgi = on`. It
is never inherited, neither by nested locations nor from a vhost, and
nothing else turns it on. The scripts are the files under `root` (or
`alias`):

```ini
[location /cgi-bin/]
alias = /srv/cgi-bin/
cgi = on
cgi_timeout = 30s
cgi_param = APP_ENV production

[location /app/]                  # scripts and static files mixed
root = /srv/site
cgi = on
cgi_extensions = cgi py
```

- **Finding the script.** `/cgi-bin/report.cgi/2024/may?x=1` runs
  `/srv/cgi-bin/report.cgi`, and the path after it, `/2024/may`, is
  `PATH_INFO`. A request for a directory runs `cgi_index` when it is set,
  or is refused (403). With `cgi_extensions`, a directory request is
  served by the static index instead.
- **The environment** is exactly the CGI variables:
  - `GATEWAY_INTERFACE`, `REQUEST_METHOD`, `QUERY_STRING`, `CONTENT_TYPE`,
    `CONTENT_LENGTH`;
  - `SCRIPT_NAME`, `SCRIPT_FILENAME`, `PATH_INFO`, `PATH_TRANSLATED`,
    `DOCUMENT_ROOT`, `REQUEST_URI`;
  - `SERVER_NAME`, `SERVER_PORT`, `SERVER_PROTOCOL`, `SERVER_SOFTWARE`,
    `HTTPS`;
  - `REMOTE_ADDR`, `REMOTE_PORT`, `REMOTE_USER`, `AUTH_TYPE`,
    `REDIRECT_STATUS`;
  - the request headers as `HTTP_*`;
  - `PATH=/usr/local/bin:/usr/bin:/bin`, and the `cgi_param`s, which may
    override any of these.

  Nothing from the server's own environment is passed.
- **The request body** goes to the script's standard input (also when it
  was spooled to disk). The script's standard error goes to the server's
  error output. It runs in its own directory.
- **The response** is the script's output. Its header block needs
  `Content-Type`, `Location` or `Status`. `Status: 404 Not Found` sets the
  status, and `Location` without a status gives a 302 redirect, so a local
  `Location` is not followed internally. Output over 1 MB is streamed to
  the client (over HTTP/1.1). Non-parsed-header (`nph-`) scripts are not
  supported.
- **Failures.** A script that stays silent for `cgi_timeout` is killed,
  with everything it started (it runs in its own process group), and the
  client gets a 504. A script that prints no valid header gets a 500, with
  the reason and exit status in the error log.

**Security.** A CGI script is a program the server runs for anyone who
can reach the URL, so a location that runs them should be as narrow as
possible, and should have `allow`/`deny` or `auth_basic` in front of it
when the scripts are not public. Cannoli refuses (403, with the reason in
the error log) to run:

- a file that resolves, through symlinks, outside `root` / `alias`;
- anything under a hidden path segment (`/.git/`, `/.env`);
- a file that is not a regular file, or not executable by the server's
  user;
- a world-writable script, or one in a world-writable directory;
- any script at all while the worker runs as root (500: set
  `server.user`).

Also:

- `..` cannot reach outside, because paths are normalised before
  matching.
- Headers whose names contain anything but letters, digits and `-` (such
  as `X_Forwarded_For`, which would pose as `HTTP_X_FORWARDED_FOR`) are
  not passed.
- The `Proxy` header is never passed ("httpoxy"), and neither is
  `Authorization`. With `auth_basic`, the script gets `REMOTE_USER`
  instead.
- Without `cgi_extensions`, every executable file under the location is a
  script. Use `cgi_extensions` where scripts and other files share a
  directory, so that an uploaded file cannot be run because it happens to
  be executable.

### 4.2.2 Client certificates (mutual TLS)

With `ssl.verify_client`, the server asks HTTPS clients (HTTP/1.1, HTTP/2
and HTTP/3) for a certificate and verifies it against `ssl.client_ca` and,
if given, `ssl.client_crl`. The handshake always completes, so a missing or
bad certificate becomes an HTTP answer (as in nginx) rather than a TLS
error the browser shows:

```ini
[ssl]
enabled = 1
cert = /etc/ssl/server.pem
key = /etc/ssl/server.key
verify_client = optional          # or "on": every HTTPS request needs one (400)
client_ca = /etc/ssl/clients-ca.pem
client_crl = /etc/ssl/clients.crl

[location /admin/]
require_client_cert = on          # 403 without a verified certificate
client_cert_subject = (^|,)O=Ops(,|$)

[location /api/]
proxy_pass = http://backend
proxy_set_header = X-Client-DN $ssl_client_s_dn
proxy_set_header = X-Client-Verify $ssl_client_verify
```

- **What the request carries:**
  - `$ssl_client_verify`: `SUCCESS`, `FAILED:reason` (`FAILED:certificate
    revoked`, `FAILED:unable to get local issuer certificate`, ...) or
    `NONE`.
  - `$ssl_client_s_dn` and `$ssl_client_i_dn`: subject and issuer, RFC
    2253 (`CN=alice,O=Eng`).
  - `$ssl_client_serial` (hex), and the validity dates `$ssl_client_v_start`
    and `$ssl_client_v_end`.
  - `$ssl_client_fingerprint` (SHA-1, as nginx) and
    `$ssl_client_fingerprint_sha256`.
  - `$ssl_client_cert` (PEM) and `$ssl_client_escaped_cert` (PEM,
    URL-encoded, for a header).
- **In handlers:** `$c->client_cert_verify()`, `_subject()`, `_issuer()`,
  `_serial()`, `_fingerprint()` (SHA-256) and `_pem()`.
- **FastCGI and CGI** get Apache's names: `SSL_CLIENT_VERIFY`,
  `SSL_CLIENT_S_DN`, `SSL_CLIENT_I_DN`, `SSL_CLIENT_M_SERIAL`,
  `SSL_CLIENT_V_START`, `SSL_CLIENT_V_END` and `SSL_CLIENT_CERT`.
- **Location rules:**
  - `require_client_cert = on` lets only verified certificates through.
  - `client_cert_subject` / `client_cert_issuer` also require the DN to
    match a regex.
  - Both are inherited by nested locations and from a vhost, like other
    access rules.
  - Anything else gets a 403.
- **Notes:**
  - `client_cert_subject` is checked only after the certificate has
    verified, so a self-made certificate with the right name does not
    pass.
  - With `client_crl`, OpenSSL checks revocation for every certificate in
    the chain, so each CA needs a CRL in the file.
  - The CA and CRL are loaded again on SIGHUP, which replaces the old ones.
  - Plain HTTP requests never carry a certificate.
  - A backend behind `proxy_pass` should only believe the certificate
    headers that Cannoli sets: `proxy_set_header` replaces any the client
    sent itself.

### 4.2.3 `auth_request`: an auth service decides

`auth_request = URI` asks another endpoint whether each request may go on,
like nginx's `auth_request`. This is how single sign-on proxies, OAuth/OIDC
gateways, JWT checkers and API-key services plug in:

```ini
[location = /_auth]               # the check: a location like any other
internal = on                     # not reachable from outside
proxy_pass = http://127.0.0.1:4180/oauth2/auth
proxy_set_header = X-Original-URI $request_uri
proxy_set_header = X-Original-Method $request_method

[location /app/]
auth_request = /_auth
auth_request_set = $user $upstream_http_x_auth_request_user
proxy_pass = http://app
proxy_set_header = X-User $user

[location /app/ > /app/health]
auth_request = off                # nested locations inherit it; this one opts out
```

- **The subrequest:**
  - It is a GET to `URI` with the original request's headers (cookies,
    `Authorization`, ...) and no body.
  - `$request_uri` and `$request_method` in the auth location are the
    original request's, so they can be forwarded as above.
  - It is dispatched like any request: a location with `proxy_pass` (an
    external service), a `library` (a check in Strada), a `return`, or the
    application's own routes.
  - It never writes to the client, and a subrequest never makes another
    auth subrequest.
- **The answer:**
  - 2xx: the request goes on.
  - 401: the client gets 401, with the auth service's `WWW-Authenticate`.
  - 403: the client gets 403.
  - Anything else (a 500, a timeout, a service that is down): the client
    gets 500, logged with the status.
- **`auth_request_set = $name VALUE`** runs after the answer arrives.
  `$upstream_http_NAME` there is a header of the auth answer. The variable
  can then be used in `proxy_set_header`, `add_header`, `fastcgi_param`,
  `return` and `log.format`, and by handlers as `$c->var("name")`.
- **`internal = on`** keeps a location for subrequests and internal
  redirects (`rewrite ... last`, a `try_files` fallback). A request from
  outside gets 404.
- **Order:** `auth_request` runs after `allow`/`deny`, the client
  certificate rules and `auth_basic` (all must pass), and before rate
  limits and rewrites.
- **Inheritance:** it is inherited by nested locations and from a vhost;
  `auth_request = off` turns it off.
- **Caching:** to cache auth answers, use `proxy_cache` in the auth
  location with a `proxy_cache_key` that includes the credentials
  (`$http_authorization`, `$cookie_session`). The default key is the
  request URI, which would share one user's answer with everyone.

### 4.3 `[upstream NAME]`

```ini
[upstream backend]
server = 10.0.0.1:8080 weight=3
server = 10.0.0.2:8080 max_fails=3 fail_timeout=30s
server = 10.0.0.3:8080 backup
least_conn                          # or ip_hash; round robin by default
health_check = /healthz interval=5s fails=2 passes=1 timeout=2s
tls = on                            # speak HTTPS to these servers
```

| | |
|---|---|
| `server = ADDR [weight=N] [max_fails=N] [fail_timeout=TIME] [backup] [down]` | A peer (`host:port`, `[v6]:port`, `unix:/path`). A name is resolved at startup to all its addresses, which are tried in turn. A peer failing `max_fails` times (default 1) is skipped for `fail_timeout` (10 s). `backup` peers are used only when the others are down |
| `round_robin` / `least_conn` / `ip_hash` (or `method = ...`) | How peers are chosen |
| `health_check = PATH [interval=] [fails=] [passes=] [timeout=]` | Active checks, run by the master: a peer is taken out after `fails` failed checks (default 2) and back after `passes` (1) |
| `tls = on` | HTTPS to the peers (as `proxy_pass = https://NAME`) |

Failure counts and health are shared by all workers.

### 4.4 `[cache NAME]`

| | Default | |
|---|---|---|
| `path` | (required) | Directory for the cache files |
| `max_size` | `100M` | The master removes the least recently used entries above this |
| `inactive` | `10m` | Entries not used for this long are removed |

### 4.5 `[limit_req_zone NAME]`

| | Default | |
|---|---|---|
| `rate` | (required) | `10r/s` or `600r/m` |
| `key` | `$remote_addr` | What is counted (any variables: `$http_x_api_key`, `$server_name$remote_addr`) |

### 4.6 `[map $SOURCE $NAME]` and `[geo [$SOURCE] $NAME]`

Define a variable from another one:

```ini
[map $http_x_tier $tier]
gold = premium
~^plat = premium-plus          # a regex (~, or ~* for case-insensitive)
default = free

[geo $network]                 # source: $remote_addr unless given
10.0.0.0/8 = internal
default = external
```

A `[map]` tries its entries in file order and the first that matches
gives the value. Plain entries are compared case-insensitively, and `~`
(or `~*`) entries are regexes whose groups are `$1`..`$9` in the value.
Note that nginx tries exact names before regexes. A `[geo]` picks the
most specific network that contains the address. Values may contain
variables. `$tier` and `$network` can then be used anywhere variables are:
in `add_header`, `return`, `proxy_set_header`, `limit_req_zone key`, or
`log.format`.

### 4.7 `[stream NAME]`

TCP (or UDP) proxying, in a process of its own:

```ini
[stream postgres]
listen = 127.0.0.1:15432
proxy_pass = db                 # an [upstream], or host:port
proxy_connect_timeout = 5s
proxy_timeout = 10m             # silence that ends a connection (UDP: 30s by default)
allow = 10.0.0.0/8
deny = all

[stream dns]
listen = udp:0.0.0.0:53         # or "listen = 0.0.0.0:53 udp", or protocol = udp
proxy_pass = 10.0.0.53:53
proxy_responses = 1             # a UDP session ends after one reply
```

TCP relays pass a half-close on. Stream listeners are bound at startup
and are not changed by a reload.

---

## 5. Variables

Usable in `return`, `rewrite`, `add_header`, `proxy_pass`,
`proxy_set_header`, `proxy_cache_key`, `fastcgi_param`, `try_files`,
`root`/`alias`, `limit_req_zone key`, `[map]` sources and `log.format`.

| Variable | |
|----------|---|
| `$uri`, `$document_uri` | The normalised path (after rewrites) |
| `$request_uri` | The path and query string as requested (rewrites, `try_files` and index files change `$uri`, not this) |
| `$args`, `$query_string`, `$is_args` | Query string; `?` if there is one |
| `$arg_NAME` | A query parameter |
| `$http_NAME` | A request header (`$http_user_agent`, `$http_x_forwarded_for`) |
| `$cookie_NAME` | A cookie |
| `$host`, `$server_name`, `$server_port` | Host (without port), the vhost's first name, the local port |
| `$scheme`, `$https`, `$server_protocol` | `http`/`https`, `on` or empty, `HTTP/1.1` / `HTTP/2.0` / `HTTP/3` |
| `$request_method`, `$request` | Method; the request line |
| `$remote_addr`, `$remote_port`, `$remote_user` | Client (after `trusted_proxies`), port, basic-auth user |
| `$content_type`, `$content_length`, `$request_length` | Request body details |
| `$request_id` | The request's ID (also `X-Request-Id`) |
| `$1` ... `$9` | Groups of the regex location, or of the last matching rewrite |
| `$status`, `$body_bytes_sent`, `$bytes_sent`, `$request_time` | Response (in `log.format` and `add_header`) |
| `$upstream_addr`, `$upstream_status`, `$upstream_response_time`, `$upstream_cache_status` | Proxying details |
| `$time_local`, `$time_iso8601`, `$msec` | Time |
| `$ssl_client_verify`, `$ssl_client_s_dn`, `$ssl_client_i_dn`, `$ssl_client_serial`, `$ssl_client_fingerprint`, `$ssl_client_fingerprint_sha256`, `$ssl_client_cert`, `$ssl_client_escaped_cert`, `$ssl_client_v_start`, `$ssl_client_v_end` | The client certificate (§4.2.2) |
| `$upstream_http_NAME` | A header of the auth answer (in `auth_request_set`), else of the proxied response |
| `$NAME` | A `[map]` or `[geo]` variable, or one set by `auth_request_set` |

`$sent_http_NAME` (response headers) is not supported and is always empty.

In `log.format`, client-supplied values are escaped, so a request cannot
forge a log line.

---

## 6. Reloading

`SIGHUP` re-reads the file. If it does not pass the checks of
`cannoli -t`, it is refused and the running configuration kept (the error
is logged). Otherwise a new generation of workers starts with it, and the
old ones finish their requests (up to `shutdown_timeout`) and exit.
HTTP/3 connections are drained the same way.

A reload picks up everything except these, which need a restart (a
warning is logged if they changed):

- `server.host`, `server.port`, `server.backlog`, `server.loop_workers`,
  `server.http`, `server.user`, `server.group`, `server.pid_file`
- `ssl.enabled`, `ssl.only`, `ssl.port`
- `server.http3`, `server.http3_workers`
- `app.library`, `fastcgi.enabled`, `fastcgi.socket`
- `[stream]` listeners

Certificates (`ssl.cert`, vhost `cert`/`key`, OCSP responses) and the
client CA and CRL (`ssl.client_ca`, `ssl.client_crl`) are loaded again on
every reload, so renewing them needs only a SIGHUP.

---

## 7. Complete examples

### An application behind its own TLS, with HTTP/2 and HTTP/3

```ini
[server]
host = ::
port = 80
workers = 8
loop_workers = true
http2 = on
http3 = on
user = www-data
pid_file = /run/cannoli.pid
health_path = /healthz

[ssl]
enabled = 1
port = 443
cert = /etc/letsencrypt/live/example.com/fullchain.pem
key = /etc/letsencrypt/live/example.com/privkey.pem

[app]
library = /srv/app/app.so

[headers]
Strict-Transport-Security = max-age=31536000
X-Content-Type-Options = nosniff

[log]
access_file = /var/log/cannoli/access.log
error_file = /var/log/cannoli/error.log
rotate_size = 100M

[location /assets/]
alias = /srv/app/public/
expires = 7d
compress = on
```

### A reverse proxy for two sites

```ini
[server]
port = 80
workers = 4
loop_workers = true

[ssl]
enabled = 1
cert = /etc/ssl/default.pem
key = /etc/ssl/default.key

[upstream shop]
server = 10.0.1.10:8080
server = 10.0.1.11:8080
least_conn
health_check = /health interval=5s

[cache pages]
path = /var/cache/cannoli
max_size = 2G

[limit_req_zone perip]
rate = 20r/s

[vhost shop.example.com]
default = 1
cert = /etc/ssl/shop.pem
key = /etc/ssl/shop.key

[location /]
host = shop.example.com
proxy_pass = http://shop
proxy_cache = pages
proxy_cache_valid = 200 5m
proxy_cache_use_stale = error timeout updating
limit_req = zone=perip burst=40

[location / > /admin/]             # inherits the limit, not the handler or the cache
allow = 10.0.0.0/8
deny = all
proxy_pass = http://shop

[vhost blog.example.com]
cert = /etc/ssl/blog.pem
key = /etc/ssl/blog.key
root = /srv/blog
try_files = $uri $uri/index.html =404

[location ~ \.php$]
host = blog.example.com
try_files = $uri =404
fastcgi_pass = unix:/run/php/php-fpm.sock
```

### A static site

```ini
[server]
port = 8080

[static]
root = /srv/www
cache_max_age = 3600
```

---

## 8. Differences from nginx

- Rewrites run after access rules, auth and rate limits, and a request
  rewritten into another location goes through that location's checks.
- Without `default = 1`, a request for an unknown host gets no vhost (the
  global locations), not the first vhost.
- A vhost's own locations are searched before the global ones, even when
  a global location is a longer prefix.
- Nesting is written `[location OUTER > INNER]`, not as nested blocks.
- `limit_req` delays requests within the burst only in loop workers.
- The cache does not answer conditional requests itself (they go to the
  upstream).
- There is no scripting in the configuration; use a `library`.
- Client certificate rules (`require_client_cert`, `client_cert_subject`,
  `client_cert_issuer`) are per location; nginx only has
  `ssl_verify_client` per server and leaves the rest to `if` / `map`.
- `$upstream_http_NAME` in `auth_request_set` is the auth answer's header,
  as in nginx; elsewhere it is the proxied response's.
