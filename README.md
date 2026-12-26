# Cannoli

A preforking web server and framework for [Strada](https://github.com/strada-lang/strada).

**Repository:** https://github.com/strada-lang/cannoli
**Documentation:** https://strada-lang.github.io/docs/cannoli/ (guides and examples) and
[docs/configuration.md](docs/configuration.md) (the configuration reference)

## Features

- **Preforking Architecture**: Multiple worker processes for high concurrency
- **URL Routing**: Static and regex-based URL routing with captures
- **HTTP Headers**: Full request/response header support with cookies
- **Static File Serving**: Built-in static file server with directory listing
- **SSL/HTTPS Support**: Secure connections via OpenSSL
- **FastCGI Support**: Run behind nginx, Apache, or other web servers
- **WebSockets**: Basic upgrade + frame helpers
- **Keep-Alive**: HTTP/1.1 persistent connections and pipelining
- **Hardened connection handling**: deadlines on every read and write
  (slowloris, slow readers, silent TLS clients), strict RFC 9112 framing
  against request smuggling, `Expect: 100-continue`
- **Operations**: pid file, privilege drop, trusted proxies
  (`X-Forwarded-For`/`-Proto`), request IDs, `Date` and custom default
  headers, crash-loop backoff, bounded SIGHUP/shutdown drains
- **Dynamic Libraries**: Load handlers from shared libraries (.so)
- **HTTP Method Filtering**: Route handlers for GET, POST, PUT, DELETE, etc.
- **Simple API**: Easy-to-use application framework

## Requirements

- [Strada](https://github.com/strada-lang/strada) installed (`strada` command in PATH)
- GCC
- zlib, OpenSSL and libffi development headers (`zlib1g-dev libssl-dev libffi-dev` on Debian/Ubuntu)

Optional, each built in when found and left out (with a warning if the
configuration asks for it) when not:

| Feature | Needs (Debian/Ubuntu) |
|---------|-----------------------|
| HTTP/2 | `libnghttp2-dev` |
| HTTP/3 (QUIC) | `libgnutls28-dev`, `g++`, `pkg-config`; ngtcp2/nghttp3 are built by `./configure --with-http3=bundled` |
| brotli compression | `libbrotli-dev` (gzip otherwise) |
| bcrypt / SHA-crypt htpasswd entries | `libcrypt-dev` (`$apr1$` and `{SHA}` work without it) |

## Building

```bash
git clone https://github.com/strada-lang/cannoli.git
cd cannoli
./configure        # optional: reports what it found, writes config.mk
make
```

`./configure --help` lists the switches: `--without-http3`,
`--without-nghttp2`, `--without-brotli`, `--without-crypt` leave a feature
out even when it is installed; `--with-…` makes a missing one an error
(`--with-nghttp2=DIR` / `--with-http3=DIR` for copies outside the system
paths; `--with-http3=bundled` builds pinned ngtcp2/nghttp3 into
`build/quic`); `--prefix=DIR` for `make install`; `--debug` for fast
unoptimized builds. Without `./configure`, `make` detects the same
libraries itself; `make distclean` forgets configure's results.

## Running

### Standalone Server

```bash
./cannoli                           # Run with defaults (port 8080, 5 workers)
./cannoli -p 3000                   # Run on port 3000
./cannoli -p 3000 -w 10            # 10 worker processes
./cannoli --config cannoli.conf    # Use configuration file
./cannoli --dev                     # Single-process development mode
```

### Static File Server

```bash
./cannoli --static /path/to/files --listing     # Serve files with directory listing
./cannoli --static ./public                      # Serve from ./public directory
./cannoli /path/to/files --listing               # Positional argument also works
```

### SSL/HTTPS Mode

```bash
./cannoli --ssl --ssl-cert cert.pem --ssl-key key.pem
./cannoli --ssl --ssl-port 8443 --ssl-cert cert.pem --ssl-key key.pem
```

### FastCGI Mode (with nginx)

```bash
./cannoli --fastcgi --socket unix:/run/cannoli/cannoli.sock   # or 127.0.0.1:9000
```

nginx configuration:
```nginx
location / {
    fastcgi_pass unix:/run/cannoli/cannoli.sock;
    fastcgi_keep_conn on;
    include fastcgi_params;
}
```

`fastcgi.socket` is `unix:/path` (or just `/path`) for a Unix-domain socket
-- created with `fastcgi.socket_mode` (default `0660`), handed to
`server.user`, removed on shutdown; a stale file from a crashed run is
replaced, a live one is refused -- or `host:port` for TCP (default
`127.0.0.1:9000`). Keep TCP on loopback or a private network: FastCGI
parameters such as `REMOTE_ADDR` and `HTTPS` are trusted as sent.

### Configuration in the style of nginx

The configuration file can do much of what nginx's does: virtual hosts,
locations, access rules, authentication, rate limits, rewrites, static
roots, reverse proxying with load balancing and health checks, FastCGI to
PHP-FPM and the like, caching, TCP stream proxying, HTTP/2, HTTP/3 and per-site TLS
certificates. Nothing of it runs unless a section asks for it; a request
that no location claims goes to the application as before.

**[docs/configuration.md](docs/configuration.md)** is the full reference:
every section and key with its default, how a request is dispatched
(vhost selection, the location search with worked examples, the order of
the checks inside a location, where the application takes over), the
variables, what a reload changes, and complete example configurations.

```ini
[server]
http2 = on                       # HTTP/2 on the TLS port (ALPN); http2_cleartext = on for h2c
http3 = on                       # HTTP/3 (QUIC) on the TLS port, over UDP; http3_workers = 2
[log]
format = '$remote_addr "$request" $status $body_bytes_sent $request_time up=$upstream_addr'

[vhost example.com]
names = www.example.com *.example.org   # also ".example.com", "~regex"
default = 1                      # for Hosts no vhost names (otherwise: no vhost)
cert = /etc/ssl/example.pem      # its own certificate (SNI); ocsp_response = file.der staples OCSP
key = /etc/ssl/example.key
add_header = Strict-Transport-Security max-age=31536000

[location /static/]              # also "= /exact", "^~ /prefix", "~ regex", "~* regex"
host = example.com               # only for that vhost (inherits its access rules)
alias = /srv/www/                # or root = /srv/www
try_files = $uri $uri/ /index.html
compress = on                    # brotli / gzip for text responses
expires = 1h

[location /admin/]
allow = 10.0.0.0/8               # first match wins; IPv6 too
allow = ::1
deny = all
auth_basic = Admin area
auth_basic_user_file = /etc/cannoli/htpasswd   # $apr1$, bcrypt, $5$/$6$, {SHA}

[limit_req_zone api]
key = $remote_addr
rate = 10r/s

[upstream backend]
server = 10.0.0.1:8080 weight=2 max_fails=3 fail_timeout=10s
server = 10.0.0.2:8080
server = 10.0.0.3:8080 backup
least_conn                       # or ip_hash; round robin by default
health_check = /healthz interval=5s fails=2 passes=1

[location /api/]
limit_req = zone=api burst=20 nodelay
proxy_pass = http://backend/     # the location prefix is replaced by "/"
proxy_set_header = Host $host
proxy_cache = main
proxy_cache_valid = 200 10m

[cache main]
path = /var/cache/cannoli
max_size = 1G
inactive = 1h

[location ~ \.php$]
root = /srv/php
fastcgi_pass = unix:/run/php/php-fpm.sock
fastcgi_param = APP_ENV production

[location /api/ > /api/admin/]   # nested: searched inside /api/, inherits its rules
auth_basic = Admin
auth_basic_user_file = /etc/cannoli/htpasswd
[location /api/ > ~ \.json$]     # a nested regex, tried before the top-level ones

[location /old/]
rewrite = ^/old/(.*)$ /new/$1 permanent
[location = /status]
return = 200 ok

[map $http_x_tier $tier]         # and [geo $where]: 10.0.0.0/8 = internal
default = free
gold = premium
~^plat = premium-plus

[stream postgres]                # TCP proxy, in a process of its own
listen = 127.0.0.1:15432
proxy_pass = 10.0.0.5:5432
```

| Directive (in `[location]` or `[vhost]`) | Does |
|---|---|
| `allow`, `deny` | Address / network rules, in order, first match wins |
| `auth_basic`, `auth_basic_user_file` | HTTP basic authentication against an htpasswd file |
| `auth_request = /URI`, `auth_request_set = $var VALUE`, `internal = on` | An auth service decides each request (SSO/OAuth proxies, JWT or API-key checks), as nginx's `auth_request`; variables from its answer go to the backend ([details](docs/configuration.md#423-auth_request-an-auth-service-decides)) |
| `require_client_cert = on`, `client_cert_subject`, `client_cert_issuer` | TLS client certificates (with `ssl.verify_client`): only verified ones, optionally by subject / issuer ([details](docs/configuration.md#422-client-certificates-mutual-tls)) |
| `limit_req = zone=Z burst=N [nodelay]`, `limit_req_status` | Leaky-bucket rate limit shared by all workers; over the burst: 503 (or the status set). Loop workers delay requests within the burst; classic workers pass them at once |
| `rewrite = REGEX REPLACEMENT [last\|break\|redirect\|permanent]` | Rewrite the URI; `last` searches the locations again |
| `return = CODE [TEXT or URL]` | Answer directly |
| `root`, `alias`, `index`, `try_files`, `autoindex`, `expires` | Static files |
| `add_header = NAME VALUE` | Add a header to every response from this location |
| `compress = on` | Brotli (when built with libbrotlienc) or gzip for text responses |
| `client_max_body_size` | Body limit for this location |
| `library = app.so[:options]` or `app.strada` | A handler library for this location, behind its access rules |
| `proxy_pass = http://UPSTREAM[/uri]`, `http://host:port`, `https://...`, `unix:/path` | Reverse proxy: request body passed on, response streamed back (large or unknown-length bodies are streamed, smaller ones buffered), WebSocket upgrades tunnelled |
| `proxy_ssl_verify = on`, `proxy_ssl_name`, `proxy_ssl_trusted_certificate` | For `https://` upstreams: verify the certificate (off by default, as in nginx) against the system CAs or the given file, for the upstream's name or `proxy_ssl_name`. The TLS handshake does not block a loop worker |
| `proxy_set_header`, `proxy_hide_header`, `proxy_connect_timeout`, `proxy_read_timeout`, `proxy_next_upstream_tries`, `proxy_websocket`, `proxy_http_version` | Proxy options. `X-Forwarded-For`, `X-Real-IP`, `X-Forwarded-Proto` and `X-Forwarded-Host` are set unless overridden; an empty value removes a header |
| `proxy_cache = ZONE`, `proxy_cache_valid = [CODES] TIME`, `proxy_cache_key` | Cache GET responses in files. Not stored: responses with `Set-Cookie`, `private`, `no-store`, `no-cache`, or a `Vary` other than `Accept-Encoding`; requests with `Authorization` bypass it. `Cache-Control: max-age` from the upstream wins over `proxy_cache_valid` |
| `proxy_cache_lock = on`, `proxy_cache_lock_timeout` | One request fetches a missing entry; the others wait for it (up to the timeout, 5 s by default) |
| `proxy_cache_use_stale = error timeout updating http_500 http_502 http_503 http_504` | Serve an expired entry when the upstream fails, or (`updating`) while another request refreshes it |
| `proxy_cache_purge = on` | `PURGE /url` removes that URL's entry (every variant); put it on a host or location only trusted addresses reach, with the same `proxy_cache_key` as the public one |
| `fastcgi_pass = unix:/path` or `host:port` or `UPSTREAM`, `fastcgi_param`, `fastcgi_index`, `fastcgi_read_timeout` | FastCGI client (PHP-FPM): the usual CGI parameters are sent, `SCRIPT_FILENAME` from `root`; responses over 1 MB are streamed |
| `cgi = on`, `cgi_extensions`, `cgi_index`, `cgi_timeout`, `cgi_param` | Run CGI scripts from `root`/`alias`. Explicit per location, never inherited; refuses symlinks out of the root, hidden paths, non-executable or world-writable files, and running as root ([details](docs/configuration.md#421-cgi-scripts)) |

Variables work in values: `$host`, `$uri`, `$request_uri`, `$args`,
`$arg_NAME`, `$http_NAME`, `$cookie_NAME`, `$remote_addr`, `$remote_user`,
`$scheme`, `$request_method`, `$request`, `$request_id`, `$server_name`,
`$status`, `$body_bytes_sent`, `$request_time`, `$time_local`,
`$time_iso8601`, `$msec`, `$upstream_addr`, `$upstream_status`,
`$upstream_response_time`, `$upstream_cache_status`, `$1`..`$9` (regex
captures), and the ones `[map]` and `[geo]` define.

Upstream peers that fail `max_fails` times are skipped for `fail_timeout`,
and active health checks (run by the master) take a peer out after `fails`
failed checks; both are shared by all workers. Retries: connection
failures always move on to the next peer; a failure after the request was
sent only for GET, HEAD and OPTIONS.

`[stream]` proxies TCP, or UDP with `listen = udp:host:port` (each client
address gets a session; `proxy_responses = 1` ends it after one reply, as
for DNS; `proxy_timeout` of silence ends it otherwise, 30 s by default for
UDP). TCP relays pass a half-close on: when one side finishes sending, the
other side is told and the reply still gets through.

`server.aio = on` makes loop workers read large static files on helper
threads, so a slow disk does not stall the worker's other connections
(classic workers use `sendfile(2)`).

`cannoli -t` checks all of this (unknown directives, bad regexes, missing
zones and upstreams), and SIGHUP reloads it; a configuration that does not
pass is refused and the running one kept. Stream listeners are bound at
startup and not changed by a reload.

**Nested locations** (nginx's `location` inside a `location`): a section
names the locations it is in, outermost first, separated by ` > `:
`[location /api/ > /api/admin/]`, `[location /api/ > /api/admin/ > = /api/admin/ping]`,
`[location /static/ > ~ \.css$]`. The outer one must come first in the
file (`^~` may be left out when naming it). The search follows nginx: in
the location that matched, its nested locations are searched the same way
(a longer nested prefix; a nested regex, which goes before the outer
level's regexes); `^~` and `=` keep their meaning at each level. A nested
location inherits the outer one's access rules, auth, limits,
`add_header`, `root` and `index` (set them again, or `auth_basic = off`, to
change them) and goes into the same vhosts (`host =` belongs on the
outermost one). As in nginx, a regex nested in `/api/` also covers
`/api/admin/x.json`, ahead of `/api/admin/`'s own settings. A nested prefix
must lie inside the outer one, and nothing nests in an exact (`=`)
location; both are configuration errors.

**HTTP/2** (`http2 = on`): needs nghttp2 at build time (`libnghttp2-dev`;
`make NGHTTP2_PREFIX=DIR` for a copy elsewhere). Requests are dispatched
like HTTP/1.1 ones, one stream at a time per connection; WebSockets fall
back to HTTP/1.1 and a handler's chunked stream is sent as one response.
nghttp2 handles the protocol's abuse cases (rapid reset, floods).

**HTTP/3** (`http3 = on`, or `--http3`; needs `[ssl]`): QUIC on the TLS
port over UDP, with the same certificate. Build the libraries once with
`./configure --with-http3=bundled` or `make quic-deps` (pinned, checksummed static builds of ngtcp2 and nghttp3
into `build/quic`; needs `libgnutls28-dev`, a C++ compiler and pkg-config),
then `make`; `QUIC_PREFIX=DIR` uses a copy elsewhere. QUIC runs in
processes of their own ("cannoli [quic]", `http3_workers`, default 1), each
with a UDP socket bound before the privilege drop (SO_REUSEPORT keeps a
client on one). A request becomes the same request hash as an HTTP/1.1
one and is dispatched in a green task, so the pipeline, libraries and
router all apply; streamed responses are collected and WebSockets stay on
HTTP/1.1, as with HTTP/2. HTTPS responses carry `Alt-Svc: h3=":PORT"`,
which is how browsers find it (set `[headers]` `Alt-Svc` to override).
Certificates (the listener's and every `[vhost]`'s, picked by SNI) are
loaded by the master before the privilege drop and again on SIGHUP. A
reload starts a fresh generation of QUIC processes; the old one sends
GOAWAY, finishes the requests in flight (up to `shutdown_timeout`) and
passes datagrams for connections it does not have to the new one.
Enabling HTTP/3 or changing `http3_workers` needs a restart. A QUIC
process is an event loop, like a loop worker: a handler that blocks the
process (rather than parking) holds up its other connections, and
`handler_timeout` watches its heartbeat. Not done: Retry tokens (address
validation), 0-RTT, migrating a connection between QUIC processes,
OCSP stapling and `max_connections_per_ip` over QUIC. Proxied and FastCGI
responses are buffered whole before they go out over HTTP/3 (over HTTP/1.1
large ones stream). Static files are memory-mapped while they are sent: do
not truncate a file that is being served.

**Not like nginx:** `limit_req` delays only in loop
workers, the cache does not answer conditional requests itself (they go to
the upstream), and there is no scripting language in the configuration
(use a `library`). Each loop-worker connection costs about 64 KB of memory (a
green task's stack); one loop worker held 10,000 concurrent in-flight
requests in testing, so plan memory accordingly.

### CGI Mode (Apache and friends)

`cannoli --cgi` serves exactly one request the old-fashioned way: the
request comes from the CGI environment variables and standard input, the
response goes to standard output, and the process exits. The same
application (a compiled `.so`, an interpreted `.strada`, or routes built
with `Cannoli::App`) therefore runs standalone, behind FastCGI, or as a
plain CGI program.

```sh
#!/bin/sh
# /usr/lib/cgi-bin/app.cgi   (chmod +x)
exec /usr/local/bin/cannoli --cgi --library /srv/app/myapp.so
```

```apache
ScriptAlias /app /usr/lib/cgi-bin/app.cgi      # needs mod_cgi or mod_cgid
# http://host/app/users/7  ->  the application sees the path /users/7
```

- The application sees the path after the script's URL (`PATH_INFO`);
  `$c->script_name()` is the script's own URL, for building links.
- `--cgi` is implied when the environment has `GATEWAY_INTERFACE=CGI/...`,
  which is how a web server runs CGI programs, so a program built on
  `Cannoli::App` can be dropped into `cgi-bin` as it is.
- Everything Cannoli prints while starting goes to standard error (the web
  server's error log); only the response reaches standard output. A handler
  that throws, or a library that fails to load, produces a `500`.
- A config file works as usual (`--cgi -c /etc/cannoli.conf`):
  `max_body_size`, `[headers]`, logging, sessions and templates apply.
- `$c->start_chunked()` / `write_chunk()` send the body as it is produced.
- Not possible under CGI: WebSockets, and keeping anything in memory
  between requests. Each request starts a process and loads the
  application (about 15 ms for a small library here); use FastCGI or the
  standalone server when that matters.

### Dynamic Library Mode

```bash
./cannoli --library ./myapp.so --dev
./cannoli -l ./lib1.so,./lib2.so    # Multiple libraries
```

## Creating Applications

### Passing the request and response

A handler receives the request as a hash and returns a response hash:
`func handle(hash %req) hash { ... }`. Every Cannoli function that works on
a request, a response or the configuration takes a **reference** to it, so
write `\%req`, `\%res` and `\%config` when you call them:

```strada
my str $agent = Cannoli::Request::get_header(\%req, "User-Agent");
Cannoli::Response::header(\%res, "X-Request-Id", "12345");
```

Passing the hash itself (`Cannoli::Response::header(%res, ...)`) is an error:
Strada flattens a hash argument into its keys and values, as Perl does.
(Before Strada's 2026-12-12 argument rules these functions took the hash
itself.)

### As a package

A program can have the server built in. Install the framework with
[pacco](https://strada-lang.org/packages.html), then compile the program as
usual; the result is one executable that is its own web server:

```bash
pacco add cannoli
strada -L pacco_modules app.strada -o app
./app -p 8080
```

(From a checkout of this repository: `strada -L lib app.strada -o app`.)
OpenSSL and zlib must be installed. HTTP/2, HTTP/3 and brotli are left out
unless the program is compiled with their flags (see `config.mk` after
`./configure`). pacco installs the modules only; the `cannoli` command comes
from `make install`.

### Simple Application

```strada
use Cannoli;

func handle_home(hash %req) hash {
    return Cannoli::Response::html(200, "<h1>Hello!</h1>");
}

func main() int {
    my scalar $app = Cannoli::App::new();
    Cannoli::App::get($app, "/", \&handle_home);
    return Cannoli::App::run($app);
}
```

A program that calls `Cannoli::App::run($app)` (or `run_dev`) accepts the
server's command-line options: `-p/--port`, `-h/--host`, `-w/--workers`,
`--fastcgi` and `--socket` override the defaults and any `App::configure` file.

### REST API

```strada
use Cannoli;

func list_users(hash %req) hash {
    return Cannoli::Response::json(200, "[{\"id\":1,\"name\":\"Alice\"}]");
}

func get_user(hash %req) hash {
    my scalar $caps = $req{"captures"};
    my str $id = $caps->[0];
    return Cannoli::Response::json(200, "{\"id\":\"" . $id . "\"}");
}

func create_user(hash %req) hash {
    my str $name = Cannoli::Request::get_param(\%req, "name");
    return Cannoli::Response::json(201, "{\"created\":\"" . $name . "\"}");
}

func main() int {
    my scalar $app = Cannoli::App::new();
    Cannoli::App::get($app, "/api/users", \&list_users);
    Cannoli::App::get($app, "/api/users/([0-9]+)", \&get_user);
    Cannoli::App::post($app, "/api/users", \&create_user);
    return Cannoli::App::run($app);
}
```

## Request Object

The request hash contains:

| Key | Description |
|-----|-------------|
| `method` | HTTP method (GET, POST, etc.) |
| `path` | Request path |
| `uri` | Full URI including query string |
| `query_string` | Query string portion |
| `http_version` | HTTP version (HTTP/1.1) |
| `headers` | Hash reference of headers (lowercase keys) |
| `body` | Request body |
| `params` | Hash reference of query/form parameters |
| `captures` | Array reference of regex captures |
| `content_type` | Content-Type header value |
| `content_length` | Content-Length header value |
| `remote_addr` | Client IP address |
| `remote_port` | Client port |

## Request Header Functions

### Reading Headers

```strada
# Get a specific header (case-insensitive)
my str $ua = Cannoli::Request::get_header(\%req, "User-Agent");
my str $host = Cannoli::Request::get_header(\%req, "Host");
my str $auth = Cannoli::Request::get_header(\%req, "Authorization");

# Check if header exists
if (Cannoli::Request::has_header(\%req, "X-Custom-Header")) {
    # ...
}

# Get all headers as hash reference
my scalar $headers = Cannoli::Request::headers(\%req);

# Get all header names as array
my array @names = Cannoli::Request::header_names(\%req);
```

### Convenience Header Functions

```strada
# Common headers
my str $ua = Cannoli::Request::user_agent(\%req);     # User-Agent
my str $host = Cannoli::Request::host(\%req);         # Host
my str $referer = Cannoli::Request::referer(\%req);   # Referer

# Content negotiation
if (Cannoli::Request::accepts_json(\%req)) {
    return Cannoli::Response::json(200, $data);
}

# AJAX detection
if (Cannoli::Request::is_ajax(\%req)) {
    # XMLHttpRequest
}
```

### Cookie Functions

```strada
# Get a specific cookie
my str $session = Cannoli::Request::get_cookie(\%req, "session");
my str $user_id = Cannoli::Request::get_cookie(\%req, "user_id");

# Get all cookies as hash
my hash %cookies = Cannoli::Request::cookies(\%req);
my array @cookie_names = keys(%cookies);
```

## Response Helpers

### Basic Responses

```strada
Cannoli::Response::text(200, "Plain text")
Cannoli::Response::html(200, "<h1>HTML</h1>")
Cannoli::Response::json(200, "{\"key\":\"value\"}")
Cannoli::Response::redirect("/new-url", 0)      # 302 temporary redirect
Cannoli::Response::redirect("/new-url", 1)      # 301 permanent redirect
Cannoli::Response::not_found()
Cannoli::Response::error_page(500, "Error message")
Cannoli::Response::method_not_allowed("GET, POST")
Cannoli::Response::internal_error("Something went wrong")
```

### Setting Response Headers

```strada
func my_handler(hash %req) hash {
    my hash %res = Cannoli::Response::json(200, "{\"status\":\"ok\"}");

    # Set individual headers
    Cannoli::Response::header(\%res, "X-Custom-Header", "value");
    Cannoli::Response::header(\%res, "X-Request-Id", "12345");

    # Set multiple headers at once
    my hash %headers = ();
    $headers{"X-Powered-By"} = "Strada";
    $headers{"X-Version"} = "1.0";
    Cannoli::Response::headers(\%res, %headers);

    return %res;
}
```

### Response Header Convenience Functions

```strada
# Caching
Cannoli::Response::cache(\%res, 3600);     # Cache for 1 hour
Cannoli::Response::cache(\%res, 0);        # Disable caching (no-cache)

# CORS (Cross-Origin Resource Sharing)
Cannoli::Response::cors(\%res, "*");                    # Allow all origins
Cannoli::Response::cors(\%res, "https://example.com"); # Specific origin

# Cookies
Cannoli::Response::set_cookie(\%res, "session", "abc123", "Path=/; HttpOnly");
Cannoli::Response::set_cookie(\%res, "user", "john", "Path=/; Max-Age=3600");
Cannoli::Response::set_cookie(\%res, "pref", "dark", "Path=/; Secure; SameSite=Strict");
```

### Responses with Custom Headers

```strada
# One-step response with headers
my hash %custom_headers = ();
$custom_headers{"X-Custom"} = "value";
$custom_headers{"X-Request-Id"} = "12345";

Cannoli::Response::text_with_headers(200, "Hello", %custom_headers)
Cannoli::Response::html_with_headers(200, "<h1>Hi</h1>", %custom_headers)
Cannoli::Response::json_with_headers(200, "{}", %custom_headers)
```

### Inspecting Response Headers

```strada
# Check if header is set
if (Cannoli::Response::has_header(\%res, "X-Custom")) { ... }

# Get header value
my str $value = Cannoli::Response::get_header(\%res, "Content-Type");

# Get all headers
my scalar $headers = Cannoli::Response::get_headers(\%res);

# Remove a header
Cannoli::Response::remove_header(\%res, "X-Unwanted");
```

## WebSockets

```strada
func ws_echo(scalar $c) hash {
    # "" = same-origin browsers only (default), "*" = any origin,
    # or a list: "https://app.example.com, https://admin.example.com"
    my scalar $ws = $c->ws_accept("", "");
    if (!defined($ws)) {
        if ($c->get_status() == 200) { $c->bad_request("Missing WebSocket headers"); }
        return $c->build_response();
    }

    $c->ws_max_message(1048576);          # optional; 1MB is the default
    while (1) {
        my scalar $msg = $c->ws_recv();   # {type => "text"|"binary", data => ...}
        if (!defined($msg)) { last; }     # peer closed (or broke the protocol)
        $c->ws_send("echo: " . $msg->{"data"});
    }
    return $c->build_response();
}
```

`ws_recv` answers pings, reassembles fragmented messages, validates UTF-8 in
text messages, enforces the message size limit (close code 1009), rejects
unmasked or malformed client frames (1002) and completes the close
handshake. Other methods: `ws_send_binary`, `ws_ping`, `ws_close($code,
$reason)`. Use these `$c->ws_*` methods from dynamically loaded libraries;
direct `Cannoli::WebSocket::*` calls from a `.so` are not safe. Bytes a
client sends right behind its upgrade request are delivered. Not supported:
extensions such as permessage-deflate.

For hash-based handlers, call `Cannoli::WebSocket::accept(\%req)`, loop on
`Cannoli::WebSocket::recv_message($ws)`, and return
`Cannoli::Response::sent(101)`.

## Complete Header Example

```strada
func handle_api(hash %req) hash {
    # Read request headers
    my str $auth = Cannoli::Request::get_header(\%req, "Authorization");
    my str $content_type = Cannoli::Request::get_header(\%req, "Content-Type");

    # Check authentication
    if (length($auth) == 0) {
        my hash %res = Cannoli::Response::json(401, "{\"error\":\"Unauthorized\"}");
        Cannoli::Response::header(\%res, "WWW-Authenticate", "Bearer");
        return %res;
    }

    # Read cookies
    my str $session = Cannoli::Request::get_cookie(\%req, "session");

    # Process request...
    my str $data = "{\"user\":\"authenticated\",\"session\":\"" . $session . "\"}";

    # Build response with custom headers
    my hash %res = Cannoli::Response::json(200, $data);

    # Set CORS headers for API
    Cannoli::Response::cors(\%res, "*");

    # Set caching
    Cannoli::Response::cache(\%res, 300);  # 5 minutes

    # Set custom headers
    Cannoli::Response::header(\%res, "X-Request-Id", "req-12345");
    Cannoli::Response::header(\%res, "X-RateLimit-Remaining", "99");

    # Set/refresh session cookie
    Cannoli::Response::set_cookie(\%res, "session", $session, "Path=/; HttpOnly; Max-Age=86400");

    return %res;
}
```

## Request Functions Reference

| Function | Description |
|----------|-------------|
| `Cannoli::Request::get_header(\%req, $name)` | Get header value (case-insensitive) |
| `Cannoli::Request::has_header(\%req, $name)` | Check if header exists |
| `Cannoli::Request::headers(\%req)` | Get all headers as hash ref |
| `Cannoli::Request::header_names(\%req)` | Get array of header names |
| `Cannoli::Request::get_cookie(\%req, $name)` | Get cookie value |
| `Cannoli::Request::cookies(\%req)` | Get all cookies as hash |
| `Cannoli::Request::user_agent(\%req)` | Get User-Agent header |
| `Cannoli::Request::host(\%req)` | Get Host header |
| `Cannoli::Request::referer(\%req)` | Get Referer header |
| `Cannoli::Request::accepts_json(\%req)` | Check if client accepts JSON |
| `Cannoli::Request::is_ajax(\%req)` | Check if XHR request |
| `Cannoli::Request::get_param(\%req, $name)` | Get query/form parameter |
| `Cannoli::Request::is_get(\%req)` | Check if GET request |
| `Cannoli::Request::is_post(\%req)` | Check if POST request |
| `Cannoli::Request::is_put(\%req)` | Check if PUT request |
| `Cannoli::Request::is_delete(\%req)` | Check if DELETE request |

## Response Functions Reference

| Function | Description |
|----------|-------------|
| `Cannoli::Response::new()` | Create empty response |
| `Cannoli::Response::text($status, $content)` | Plain text response |
| `Cannoli::Response::html($status, $content)` | HTML response |
| `Cannoli::Response::json($status, $content)` | JSON response |
| `Cannoli::Response::redirect($url, $permanent)` | Redirect (0=302, 1=301) |
| `Cannoli::Response::not_found()` | 404 response |
| `Cannoli::Response::error_page($code, $msg)` | Error page |
| `Cannoli::Response::method_not_allowed($allowed)` | 405 response |
| `Cannoli::Response::internal_error($msg)` | 500 response |
| `Cannoli::Response::sent($status)` | Mark response already sent (status for logging) |
| `Cannoli::Response::header(\%res, $name, $val)` | Set single header |
| `Cannoli::Response::headers(\%res, %hdrs)` | Set multiple headers |
| `Cannoli::Response::get_header(\%res, $name)` | Get header value |
| `Cannoli::Response::has_header(\%res, $name)` | Check if header set |
| `Cannoli::Response::remove_header(\%res, $name)` | Remove header |
| `Cannoli::Response::cache(\%res, $seconds)` | Set cache headers (0=no-cache) |
| `Cannoli::Response::cors(\%res, $origin)` | Set CORS headers |
| `Cannoli::Response::set_cookie(\%res, $name, $val, $opts)` | Set cookie |
| `Cannoli::Response::text_with_headers($status, $body, %hdrs)` | Text + headers |
| `Cannoli::Response::html_with_headers($status, $body, %hdrs)` | HTML + headers |
| `Cannoli::Response::json_with_headers($status, $body, %hdrs)` | JSON + headers |
| `Cannoli::Response::status(\%res, $code)` | Set status code |
| `Cannoli::Response::content_type(\%res, $type)` | Set Content-Type |
| `Cannoli::Response::body(\%res, $content)` | Set body |
| `Cannoli::Response::write(\%res, $content)` | Append to body |

## Configuration File

The essentials are below; [docs/configuration.md](docs/configuration.md)
lists every key, its default and whether a reload applies it.

```ini
[server]
host = 0.0.0.0
port = 8080
workers = 5
max_requests = 1000  # recycle a worker after N requests (0: never)
timeout = 30         # max silence while reading a request (seconds)
header_timeout = 20  # the whole header block / TLS handshake must arrive within this
body_min_rate = 1024 # after `timeout` seconds a body must average >= this many bytes/s (0: off)
write_timeout = 30   # a response write that makes no progress for this long is dropped
keep_alive = true
keep_alive_timeout = 2  # idle seconds between requests on a kept-alive connection
keep_alive_requests = 100  # requests served on one connection before it is closed (0: no limit)
handler_timeout = 60    # a worker whose handler makes no progress for this long is killed and replaced (0: never)
max_body_size = 10485760
body_spool_size = 1048576  # a larger request body is received into a temporary file, not memory (0: never)
body_spool_dir = /var/tmp  # where (default: $TMPDIR or /tmp)
body_in_memory = true      # false: hand a spooled body to the handler as a file ($c->body_file()), body empty
max_header_size = 8192
shutdown_timeout = 10   # grace for stopping (SIGTERM) or retiring (SIGHUP) workers before SIGKILL
pid_file = /run/cannoli.pid
user = www-data      # drop to this user/group after binding (only when started as root)
group = www-data
trusted_proxies = 127.0.0.1, 10.0.0.0/8  # believe X-Forwarded-For/-Proto and X-Request-Id from these
request_id = true    # send X-Request-Id (generated, or a trusted proxy's)
tokens = true        # send "Server: Cannoli/1.0"
tick_interval = 30   # seconds between cannoli_tick() calls (0: no ticker)
tick_max = 1000      # ticks before the ticker is recycled
tickers = 1          # how many ticker processes
http = true          # false: no listener or request workers, tickers only
loop_workers = false # true: event-loop workers (many connections per process)
http2 = false        # HTTP/2 on the TLS port (needs nghttp2)
http3 = false        # HTTP/3 over UDP on the TLS port (needs a build with HTTP/3)
health_path = /healthz             # answered before anything else
rate_limit = 0                     # requests per rate_limit_window per client (0: off)
max_connections_per_ip = 0         # concurrent connections per client (0: no limit)

[ssl]
enabled = true
port = 443
cert = /path/to/cert.pem
key = /path/to/key.pem
min_version = 1.2    # or 1.3

[fastcgi]
enabled = false
socket = 127.0.0.1:9000

[headers]            # added to every response that does not set them itself
X-Content-Type-Options = nosniff
Referrer-Policy = strict-origin-when-cross-origin

[static]
root = ./public
listing = true

[app]
library = lib1.so, lib2.so
library_prefixes = false   # true: old library interface (STATUS:/REDIRECT:/RESPONSE: in the returned string)

[log]
level = info
access_file = /var/log/cannoli/access.log
error_file = /var/log/cannoli/error.log
rotate_size = 50M    # rotate a log file when it reaches this size (0: off, the default)
rotate_keep = 5      # old files kept (access.log.1 ... access.log.5)
```

A `#` starts a comment at the beginning of a line, or after whitespace
following a value; a `#` inside a value (`color = a#b`, a password hash, a
URL fragment) is kept, and a quoted value is taken verbatim.

Request paths are normalised before routing: escapes of unreserved
characters are decoded (`/%61dmin` is `/admin`), `.` and `..` segments are
resolved and repeated slashes merged, so one resource has one spelling.
Other escapes (`%2F`, `%20`, ...) are left as sent, a trailing slash is
significant, and the original is in `$req{"raw_path"}`.

`handler_timeout`: in a classic worker the clock runs while a handler does
(streamed chunks count as progress); in a loop worker it watches the event
loop itself, so only a handler that blocks the whole worker trips it.
WebSocket handlers are exempt, and `$c->long_running()` exempts any other
handler that is meant to sit idle. While clients are waiting for a classic
worker, responses are sent with `Connection: close` so that persistent
connections cannot keep every worker to themselves.

Request bodies over `body_spool_size` are written to a private temporary
file as they arrive, so slow uploads do not each hold their body in memory
while it trickles in. By default the file is read just before the handler
runs and removed, and handlers see the body as before. With
`body_in_memory = false` the body stays on disk: `$c->body()` is empty,
`$c->body_file()` is the path (removed after the request), and form or
multipart parsing of that body is left to the handler. Chunked request
bodies and FastCGI requests are always read into memory.

Rejected requests (400, 408, 413, 431, 417) are written to the access log
with the reason in place of the request line, and to the error log at
`warn`. Log rotation is done by the master; `logrotate` with plain renames
works too, since the files are reopened for every line.

Set `server.keep_alive = false` or pass `--no-keep-alive` to always close each response.
`static.cache_max_age = N` adds `Cache-Control: public, max-age=N` to static
files; files over 256KB are streamed from disk rather than loaded into memory.
Compressible files (text, JSON, JS, CSS, SVG, ...) are served from a
precompressed `file.br` / `file.gz` next to them when the client accepts it
and it is at least as new (`static.precompressed`, default on), otherwise
gzipped on the fly between 256B and 1MB (`static.gzip`, default on), with
`Vary: Accept-Encoding` and a per-encoding ETag. Range requests get the
uncompressed bytes.

Templates are cached, and reread when the file's modification time or
size changes. The router's `rate_limit` middleware counts in the shared
scoreboard, so its limit holds across all workers.

Two requests on one session may overlap: each save writes only what that
request changed on top of the stored copy, and expired session files are
removed as sessions are saved (at most every five minutes).
Sessions are stored under `/tmp/cannoli_sessions` (or the directory given to
`Cannoli::Session::configure`) only if it is a private directory owned by the
server user; otherwise a per-user `...-<uid>` directory is used. Call
`$c->session_regenerate()` after a login to issue a new session ID.
`$c->set_cookie(name, value, path, max_age)`: `max_age` > 0 persists the
cookie, 0 or -1 makes it a browser-session cookie; `$c->expire_cookie(name)`
deletes one.
Command-line options override the config file regardless of their order.
`cannoli -t -c FILE` validates a configuration without starting.

## Running in Production

- **Build optimized**: `make` (the default). `make STRADA_FLAGS="-O0 --no-lto"`
  gives fast, unoptimized development builds.
- **Behind a reverse proxy** (recommended for TLS termination, HTTP/2 and
  static assets): bind to loopback and list the proxy in
  `server.trusted_proxies`; `$c->remote_addr()` then reports the client from
  `X-Forwarded-For`, `$c->scheme()` / `$c->is_secure()` honor
  `X-Forwarded-Proto` (session cookies get `Secure` automatically), and the
  proxy's `X-Request-Id` is reused. The admin endpoint is always authorized
  by the real socket address, never by forwarded headers.
- **Directly on ports 80/443**: start as root with `server.user`/`server.group`;
  sockets are bound first, then the master and all workers switch user
  (supplementary groups are reset, configured log files are chowned to the
  new user). Libraries' `cannoli_init` runs before the switch. The pid file
  stays root-owned, so the unprivileged master may not be able to remove it.
- **FastCGI mode** honors `pid_file`, `user`/`group` and `max_body_size`; the
  connection timeouts above apply to HTTP/HTTPS mode (FastCGI's peer is the
  trusted front-end server).
- **Timeouts**: every request read is bounded (`header_timeout`, `timeout`,
  `body_min_rate`) and every response write (`write_timeout`), so slow or
  silent clients cannot hold workers; a client that times out mid-request
  gets `408`. Size limits answer `413`/`431`; malformed or ambiguous framing
  (whitespace before a colon, bare CR/LF, obsolete line folding, TE with
  Content-Length, duplicate Host, invalid chunk sizes/extensions) gets `400`.
- **Process supervision**: write a `pid_file` for init scripts, or run under
  systemd (`Type=simple`, `KillSignal=SIGTERM`, `ExecReload=/bin/kill -HUP $MAINPID`).
  A handler that throws produces a `500` (details go to the error log, not the
  client) and the worker keeps serving; workers that crash right after
  starting are respawned with exponential backoff instead of a fork storm.
- **Logs** are reopened on every write, so `logrotate` needs no signal.
  Access-log fields that come from the client are escaped.
- **systemd**: `contrib/cannoli.service` (Type=notify -- Cannoli reports
  READY / RELOADING / STOPPING and pings `WatchdogSec`), `contrib/cannoli.conf`
  (an annotated production configuration) and `contrib/nginx-proxy.conf`.
- **Reload** (`systemctl reload cannoli` / SIGHUP): the config file is
  re-read and validated -- an invalid one is rejected and the running
  configuration stays -- then a fresh worker generation starts with the new
  settings and the old one drains. TLS certificates and settings are
  reloaded too (point a certbot deploy hook at `systemctl reload`).
  Listener, user, pid-file, worker-mode and library changes are reported as
  needing a restart. Command-line options keep overriding the file.
- **Health and metrics**: `server.health_path = /healthz` answers
  `{"status":"ok","workers":N,"busy":M,"uptime_sec":S}` (exempt from rate
  limits, cheap enough for load-balancer probes). With `[admin] enabled`,
  `/__admin/metrics` serves Prometheus text: requests by status class, a
  latency histogram, bytes, open connections, busy/idle workers, timeouts,
  handler errors and limit rejections -- summed across all workers through
  a shared-memory scoreboard.
- **Per-client limits**: `server.max_connections_per_ip` caps simultaneous
  connections from one socket address (trusted proxies exempt; excess
  connections get 429 and are closed); `server.rate_limit` /
  `server.rate_limit_window` cap requests per client address (the forwarded
  address behind a trusted proxy) with a 429 and `Retry-After`. Both are
  shared across workers.
- **TLS** (direct HTTPS): the full chain in `ssl.cert` (e.g. Let's Encrypt
  `fullchain.pem`) is served; `ssl.min_version` (1.2 default, or 1.3),
  `ssl.ciphers` (TLS 1.2; default: ECDHE with AES-GCM / ChaCha20 only),
  `ssl.ciphersuites` (TLS 1.3), server cipher preference, no renegotiation,
  ALPN `http/1.1` (plus `h2` with `server.http2`); `server.http3` adds
QUIC on the same port over UDP (open it in the firewall).
- **Robustness testing**: `t/test_fuzz.strada` (parser fuzzing; seed and
  size via `CANNOLI_FUZZ_SEED` / `CANNOLI_FUZZ_ITERS`), `t/test_fuzz_http.sh`
  (malformed requests against live servers; `tools/fuzz_http.py`), and
  `tools/soak.sh [seconds] [concurrency]` (sustained load with worker memory
  sampling). `sudo t/test_privdrop.sh` checks the privilege drop as root.

## Dynamic Library Interface

A handler library is a shared object that exports `cannoli_dispatch`. It
receives the Cannoli object for the request, builds the response on it and
returns a non-empty string to say "handled" (`$c->done()`), or `""` to leave
the request to the next library, the router, or the 404 page.

```strada
# myapp.strada
func cannoli_init(str $config) int {      # optional; 0 stops the server from starting
    return 1;
}

func cannoli_dispatch(scalar $c) str {
    if ($c->path() eq "/api/hello") {
        $c->render_json({"message" => "Hello " . $c->param("name")});
        return $c->done();
    }
    if ($c->path() eq "/old") {
        $c->redirect("/api/hello", 0);
        return $c->done();
    }
    return "";                             # not mine
}
```

Build and run:
```bash
strada --shared myapp.strada -o myapp.so
./cannoli --library ./myapp.so --dev
./cannoli --library "./myapp.so:key=value;other=value"   # options for cannoli_init
```

How the response is chosen when `cannoli_dispatch` returns a non-empty string:

1. `$c->framed_response("RESPONSE:status:headers_len:headers:body")` was
   called: that complete response (headers as `Name:value\n` lines). For
   libraries that build the whole response themselves.
2. The handler set anything on `$c` (`status`, `set_header`, `render_*`,
   `redirect`, `set_cookie`, a chunked stream, a WebSocket): `$c` is the
   response. If it wrote no body, the returned string is the body.
3. Otherwise the returned string is the body: `application/json` when it
   starts with `{` or `[`, else `text/plain`, both with
   `X-Content-Type-Options: nosniff`.

A large file, or a part of one, as the body:
`$c->send_file_range($path, $offset, $length)` (`$offset` 0 and the rest
of the file when left out). The server sends those bytes from disk after
the headers, with `sendfile(2)` where it can, so they are never whole in
memory, and the response carries their `Content-Length` (unlike a chunked
stream). Status, content type and headers stay the handler's: set `206`
and `Content-Range` for a part. It returns 0, and changes nothing, when
`$path` is not a regular file or the range is not inside it.

A returned string is never searched for directives and never served as HTML
because it starts with `<`. Earlier versions treated `STATUS:code:...`,
`REDIRECT:url` and `RESPONSE:...` at the start of the returned string as
instructions, so a handler that returned text containing user input could be
made to redirect, pick a status or add headers. Libraries that rely on those
prefixes keep working with `library_prefixes = true` under `[app]`; new code
should use `$c`. `$c->{"_abi"}` is 2 on servers with this interface, for
libraries that must run on both.

A library that fails to load, or whose `cannoli_init` returns 0, stops the
server from starting.

Other optional exports: `cannoli_after_request($c, $elapsed_ms)`,
`cannoli_worker_exit()`, `cannoli_tick()`.

### Interpreted applications (no build step)

Give `--library` (or `library =`, or a `[library]` mount) a `.strada` file
instead of a `.so` and Cannoli runs it in the Strada bytecode VM that is
linked into the server. Cannoli itself is always compiled; only the
application is interpreted.

```bash
./cannoli --library ./examples/myapp.strada --dev      # edit the file, reload the page
./cannoli --library "./app.strada:reload=1;lib=./lib;greeting=Ciao"
strada --shared app.strada -o app.so && ./cannoli --library ./app.so   # the same file, compiled
```

The script is an ordinary handler library: `cannoli_dispatch($c)` and,
optionally, `cannoli_init`, `cannoli_after_request`, `cannoli_worker_exit`
and `cannoli_tick`, in package `main`. `examples/myapp.strada` runs both
ways unchanged.

| Option (after `app.strada:`) | Meaning |
|---|---|
| `reload=1` / `reload=0` | Reread the file when it changes (checked once a second). On by default with `--dev`, off otherwise. A version that fails to load is logged and the last good one keeps serving. |
| `lib=DIR` | A directory for the script's own `use` (repeatable). The script's directory is searched too. |

The whole option text is passed to the script's `cannoli_init`.

What is different from a compiled library:

- **Use `$c`'s methods.** Interpreted code cannot read the object's fields
  (`$c->{"_path"}`) or call Cannoli's package functions
  (`Cannoli::Response::...`). `$c->html_escape($text)` exists for that
  reason.
- **One VM for all scripts.** Put each application's helper functions in
  its own `package`; file-level `my` variables are per worker and are reset
  when the script reloads.
- **One handler at a time per worker.** That is how classic workers (the
  default) run anyway. With `--loop-workers`, a handler that waits inside
  the VM (a slow client on a chunked stream, a WebSocket) makes the
  worker's other interpreted requests queue behind it, for up to 30 seconds
  before they get a 503. Use classic workers, or compile the application,
  for long-lived connections.
- **Speed.** The example's text route measured about 86% of the compiled
  library's throughput; code that computes more itself will be further
  behind. Memory per worker is about 13 MB higher.
- **Modules with inline C** (`__C__` blocks, as in Strada's `JSON` module)
  work: the VM compiles those blocks with `gcc` the first time and caches
  the result under `~/.cache/strada/cblocks`. That needs `gcc` and the
  Strada runtime header on the machine; Cannoli finds the header in
  `/usr/local/lib/strada` (or wherever `STRADA_HOME` points).
- A script that does not load, or whose `cannoli_init` returns 0, stops the
  server from starting, like any other library.

### Perl handlers

`contrib/perl` embeds a Perl interpreter (`cd contrib/perl && make`, then
`make test`):

```bash
./cannoli --library "./contrib/perl/cannoli_perl.so:script=app.pl;handler=MyApp::handle"
```

```perl
package MyApp;
sub handle {
    my ($c) = @_;
    return $c->render_json({ hello => $c->param('name') }) if $c->path eq '/api/hello';
    return;                                # sets nothing: declined (404)
}
sub child_init { }                         # optional: runs once in each worker (reconnect here)
1;
```

See `contrib/perl/README.md`.

## Long-lived handlers and worker recycling

A handler that keeps its connection open (WebSockets, streaming) can ask
`$c->worker_draining()` whether its worker is recycling, reloading or
shutting down, and end the connection so the worker can exit; clients
reconnect to a fresh worker.

[Terminale](https://github.com/strada-lang/terminale), a web terminal with
tabs and persistent sessions, is a Cannoli module built this way.

## Examples

See the `examples/` directory:

- `headers_demo.strada` - HTTP headers demonstration
- `static_server.strada` - Static file server
- `api_app.strada` - REST API example
- `perl/` - a Perl application (`examples/perl/run.sh`)

- `myapp.strada` - a handler library (`cannoli_dispatch($c)`): text, JSON,
  redirect, cookie, chunked stream. Run it interpreted
  (`--library examples/myapp.strada`) or compiled; `myapp.conf` loads the
  compiled one, `multi_lib.conf` mounts it under a prefix

## Architecture

```
                    +------------------+
                    |  Master Process  |
                    |  (manages pool)  |
                    +--------+---------+
                             |
        +--------------------+--------------------+
        |                    |                    |
   +----v----+          +----v----+          +----v----+
   | Worker 1|          | Worker 2|          | Worker N|
   |         |          |         |          |         |
   +---------+          +---------+          +---------+
```

- Master process spawns and monitors workers
- Each worker handles requests independently
- Workers recycle after `max_requests`
- Background jobs: a library that exports `cannoli_tick()` gets one extra
  process, the ticker, that calls it every `tick_interval` seconds. It is
  respawned if it dies, recycled after `tick_max` ticks, and stopped (with
  `cannoli_worker_exit()`) on shutdown. A tick that throws is logged.
  `tickers = N` runs N of them; `http = false` makes a background-job
  server with only tickers (for a job queue's workers on another machine).
- Graceful shutdown via SIGTERM/SIGINT
- Zero-downtime worker rotation via SIGHUP (starts a fresh worker generation,
  then drains the old generation). Listener and configuration changes require
  a new master process.

## License

GNU General Public License v2. See [LICENSE](LICENSE) for details.

Part of the [Strada](https://github.com/strada-lang/strada) project.
