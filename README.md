# HTTP/2 for Kemal

The `http2` shard adds [HTTP/2 support to Kemal](https://github.com/kemalcr/kemal/issues/783)
over TLS. Clients can negotiate `h2` or `http/1.1` on the same listener. Clients
without ALPN use Crystal's HTTP/1.1 processor. Each HTTP/2 stream gets its
own Kemal context and runs through the normal middleware and route chain.

This first beta is intended for integration and deployment testing. Installing
Kemal alone leaves its dependencies, compiler requirements and listener
unchanged. See the [release notes](docs/release-notes.md) for compatibility and
validation limits.

## Requirements

- Crystal 1.12+ (1.x) with OpenSSL and Kemal 1.15.x
- [libnghttp2](https://nghttp2.org/documentation/programmers-guide.html)
  and its development files at build time, with the matching shared library
  installed in the runtime image for dynamically linked builds
- Shards and pkg-config. Local tests also use Node.js 22+ and the OpenSSL CLI.

For production, use a maintained Crystal 1.x release with the
[1.22.3 security fixes](https://github.com/crystal-lang/crystal/releases/tag/1.22.3),
including validation of HTTP/1.1 chunk sizes. Update OpenSSL and
libnghttp2 through your system package manager. The 1.12 minimum is
for source compatibility. We tested 1.22.3 with four workers.
The [scheduler comparison](docs/local-validation.md#parallel-scheduler-compatibility)
covers the [1.22.1 fix for concurrent select timeouts](https://github.com/crystal-lang/crystal/pull/17640)
and the limits of the amd64 checks.

```sh
# macOS
brew install libnghttp2 pkg-config openssl@3

# Debian / Ubuntu
sudo apt-get install libnghttp2-dev libssl-dev pkg-config openssl
```

## Add to a Kemal app

Add the dependency to `shard.yml` and run `shards install`.
Commit the application's `shard.lock` to pin the revision.

```yaml
dependencies:
  http2:
    github: kemalcr/http2
    version: 0.1.0-beta.1
```

To test a sibling checkout, replace `github: kemalcr/http2` with
`path: ../http2` and keep the explicit prerelease version.

Upgrading from an alpha? Review the [new listener defaults](docs/release-notes.md#upgrading-to-010-beta1) first.
Shards cannot resolve this adapter and `ysbaddaden/http2` in the same
dependency graph because both use the name `http2`.

Register routes and middleware before enabling the listener. Use a dedicated
TLS context. The adapter sets TLS restrictions and installs its ALPN callback
on this context. Keep the same context when running the server, including
when passing CLI options.

```crystal
require "http2"

get "/" do |env|
  "Hello from Kemal over #{env.request.version}"
end

tls = OpenSSL::SSL::Context::Server.new
tls.certificate_chain = ENV["TLS_CERT"]
tls.private_key = ENV["TLS_KEY"]
Kemal::HTTP2.enable(tls)
Kemal.run
```

Requiring the shard leaves server selection unchanged. `enable` returns a
`Kemal::HTTP2::Server` and refuses to replace an existing server.
The [default limits](#operating-the-server) allow 256 connections and
128 running handlers across both protocols. Size them for your file
descriptor budget, memory per request, upstream pools and long-lived requests.

## Early Hints

Use `Kemal::HTTP2.early_hints` to send a 103 response while preparing the
final response. Pass only the fields intended for this hint. The helper
returns `true` when the hint is queued. It returns `false` on HTTP/1.1,
after the final response has been committed, or when the fields exceed the
64 KiB libnghttp2 can send. A final header block over that limit becomes a
500. A successful hint leaves the final status, headers and body available
to the handler.

```crystal
get "/page" do |env|
  assets = HTTP::Headers{"Link" => "</style.css>; rel=preload; as=style"}
  Kemal::HTTP2.early_hints(env, assets)
  env.response.headers["Link"] = assets["Link"]
  "<link rel=stylesheet href=/style.css>"
end
```

A stream may carry multiple [103 responses](https://www.rfc-editor.org/rfc/rfc8297.html#section-2).
A route that finishes with a 1xx or 600–999 status, including
101 Switching Protocols, gets an empty 500 and a server warning. Use the
helper for hints. The server handles 100 Continue automatically.

## Local smoke test

From this checkout, generate a one-day certificate for loopback.

```sh
shards install
mkdir -p .crystal
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj '/CN=localhost' \
  -addext 'subjectAltName=DNS:localhost,IP:127.0.0.1' \
  -keyout .crystal/local.key -out .crystal/local.crt
TLS_CERT=.crystal/local.crt TLS_KEY=.crystal/local.key \
  crystal run examples/server.cr -- --bind 127.0.0.1 --port 3443
```

Use a curl build with HTTP/2 support. Check that the first response reports
`HTTP/2.0` and the second reports `HTTP/1.1`.

```sh
curl --cacert .crystal/local.crt --http2 https://127.0.0.1:3443/
curl --cacert .crystal/local.crt --http1.1 https://127.0.0.1:3443/
```

## Operating the server

Override individual settings with named arguments to `Kemal::HTTP2.enable`.

| Option | Default | Scope |
| --- | --- | --- |
| `max_connections` | `256` | Socket limit across all listeners on the server |
| `max_handlers` | `128` | Running handlers across HTTP/2 and HTTP/1.1 on the server |
| `max_client_connections` | 3/4 of `max_connections` | Sockets from one client address |
| `max_client_handlers` | 3/4 of `max_handlers`, at least `max_streams` | Running handlers for one client address across both protocols |
| `max_streams` | `100` | Per connection, caps both open HTTP/2 streams and running handlers, including handlers still running after a reset |
| `idle_timeout` | `60.seconds` | Idle HTTP/2 connection with no open streams. PING and other control frames do not extend it |
| `stream_timeout` | `120.seconds` | Stream without protocol progress, also the HTTP/2 socket write timeout |
| `handshake_timeout` | `10.seconds` | Total time for TLS negotiation, also its socket read and write timeout |
| `fallback_timeout` | `60.seconds` | HTTP/1.1 socket read and write timeout after negotiation, including keep-alive and upgrades |
| `headers_timeout` | `30.seconds` | Total time to receive a request head. HTTP/1.1 adds it to `fallback_timeout`, which covers the wait for the first byte |

**Upgrading from unlimited defaults.** Omitting `max_connections`,
`max_handlers` or `fallback_timeout` now applies the limits above.
Explicit positive values still take precedence. Passing `nil` for either
capacity limit disables that limit. Passing `fallback_timeout: nil`
leaves HTTP/1.1 socket timeouts unchanged. Check idle intervals on
upgraded connections and long-lived HTTP/1.1 responses before upgrading.

Each socket counts from acceptance through close, including TLS
negotiation, HTTP/2 and HTTP/1.1. At capacity, the server closes
additional sockets before TLS negotiation. No HTTP response can be sent
at this point.

A handler occupies a slot until it returns, even if its response has
finished or its HTTP/2 connection has closed. An HTTP/1.1 upgrade retains
its slot until the upgraded connection ends. A new HTTP/2 stream that
exceeds either handler limit receives [`REFUSED_STREAM`](https://www.rfc-editor.org/rfc/rfc9113.html#section-8.7)
before dispatch or 100 Continue. At the server limit, an HTTP/1.1 request
receives [503](https://www.rfc-editor.org/rfc/rfc9110.html#section-15.6.4)
with `Connection: close`. Neither request enters Kemal middleware.
Include SSE, upgraded connections and application cleanup in capacity
planning. Detached background work needs a separate limit.

When a dispatched stream closes, the session checks for handlers still
finishing before it processes the next socket input. If running handlers
outnumber open streams, the session yields once to let runnable writers
finish. It does not wait for cleanup. The same admission limits apply
if those handlers are still running.

The per-client limits keep one address from filling the listener with idle
connections or slow uploads. With the defaults, one client can hold 192
connections and 100 handlers. A client is an IPv4 address or an IPv6 /64
network. Lower both limits when browsers connect directly. If all traffic
arrives through a proxy, load balancer or NAT64 gateway, it shares one
client. Pass `nil` for both options there and limit clients at the proxy.
Requests over the limit are refused like those over the listener limits.

Each HTTP/2 connection can make the server reset up to 1,000 started
requests for protocol errors, plus 33 per second. Beyond that, the session
ends with `ENHANCE_YOUR_CALM`. This matches the limit libnghttp2 1.57 and
later apply by default to resets sent by the client. Requests rejected
before they reach a handler, timeouts and application errors don't count.
Recent libnghttp2 versions also limit malformed messages on their own, by
default to 1,000 plus 33 per second in 1.68 and 10,000 plus 330 per second
in 1.72.

Timeouts must be positive. HTTP/2 sessions schedule the next check using
the remaining time for idle, stream and header deadlines. Checks have
one-second resolution. With the defaults a quiet session waits up to
30 seconds between checks. Incoming events and shutdown still wake it.
The listener checks TLS negotiation and HTTP/1.1 request heads at least
once per second, so a peer sending one byte at a time can't hold
a connection slot indefinitely. With `fallback_timeout: nil` there is no
limit on slow HTTP/1.1 request heads.
Payload fragments of a DATA frame or header block count as progress on
the receiving stream even before the frame is complete. A header block
that takes longer than `headers_timeout` ends the HTTP/2 connection with
`ENHANCE_YOUR_CALM`, since no other frame can arrive in the meantime.
Send SSE heartbeats more frequently than the stream timeout. Set the
server's `max_headers_size` and `max_request_line_size` before listening to
adjust the header list and request path limits. Both accept values from
0 through `Int32::MAX - 1` bytes, leaving room for the HTTP/1.1 parser
to read one extra byte. Monitor `active_connections`
for admitted sockets, `pending_handshakes` for sockets still negotiating TLS
and `active_sessions` for established HTTP/2 sessions. `active_handlers`
counts admitted work across both protocols. Each is a snapshot taken when
called. TLS negotiation and both protocols preserve shorter socket timeouts. Socket
timeouts apply to individual blocking operations. Use application deadlines
for total request duration and work independent of network I/O.

`Kemal.config.max_request_body_size` applies to Kemal's parameter parsing.
Budget for concurrent requests. With 128 active handlers, buffering
8 MiB per handler would consume 1 GiB for request bodies alone.
Code reading `env.request.body` directly must enforce its own total limit.
When the initial HTTP/2 headers end the stream, an explicit
`Content-Length: 0` gives the handler an empty body at EOF. With no
length field, the body is `nil` and the field stays absent, including
on POST and PUT requests.
Read large bodies incrementally. The receive buffer allocates on the
first nonempty DATA chunk. Up to 256 bytes fit in a small initial ring.
A larger first chunk skips this stage and starts with at least 4 KiB.
The ring grows with unread bytes up to the 65,535-byte stream window.
The adapter releases the buffer once the upload has ended and the last
byte has been read.
Cancellation discards unread data immediately. A handler that only needs a
prefix can close the HTTP/2 request body to release unread data and still
send its response. At 100 fully buffered uploads,
budget about 6.25 MiB per connection for the live rings, plus temporary
allocations, handler, TLS and protocol overhead.

While the upload is open, the handler reports bytes read to the session
in batches of at least 32,767 bytes. If one stream reports at least
65,535 bytes while other streams are open, before it queues response
data or reaches upload EOF, the session raises the connection receive
window to 256 KiB for the rest of the connection. This allows more data
in flight across streams. The per-stream window stays at 65,535 bytes.
See the [upload measurements](docs/local-validation.md#upload-flow-control).

Each listener reuses cleared buffers across streams. It caches at
most sixteen 16 KiB buffers, eight 32 KiB buffers and four 65,535-byte
buffers (under 768 KiB of idle buffer capacity in total). An upload ring returns
only after growth has copied its unread bytes, the last read and end of
stream have both occurred, or the body has been cancelled. Shallow copies
opt out of reuse. Closing the listener drops cached buffers and prevents
late returns from filling the cache again.

Before the TLS handshake the adapter disables TCP read-ahead. HTTP/1.1
gets its earlier read mode back after negotiation. HTTP/2 reads encrypted
bytes directly into 4 KiB buffers. After a read fills one, subsequent
reads on that connection use 16 KiB buffers. Once OpenSSL has copied
the encrypted bytes, the session reuses that read buffer for plaintext.
Short exchanges reuse one 4 KiB buffer. After growth, the reader can
fill a second buffer while the session processes the first. The reader
waits when both are in use, limiting read storage to 32 KiB per connection.
After ten seconds without a read of at least 4 KiB, the next short read
returns the connection to a single 4 KiB buffer. A completely quiet
socket keeps its buffers until traffic resumes or the connection closes.
The TLS wrapper batches small HTTP/2 writes in at most 4 KiB. When
multiple streams are open, up to eight ready buffered responses with
bodies of at most 128 bytes can share a flush. The session never waits
for the next response to form a batch. It processes each response
through libnghttp2 in order and flushes before handling other events.
An explicit flush still takes effect immediately.
See the [small response and shutdown measurements](docs/local-validation.md#small-responses-and-connection-shutdown).

For buffered HTTP/2 responses, the adapter can start with enough storage
for a single 128-byte, 1 KiB or 4 KiB write. Each stage adds one byte because
Crystal sends a write equal to the buffer size directly. The buffer grows
as needed, up to the configured size, with at most three copies of pending
data. The configured size still determines when a write bypasses buffering
and how long a draft can be replaced or its length inferred.

Responses using a 32 KiB output buffer share the listener's eight slots
of that size with uploads. A successful close returns the buffer after
the session has copied all pending bytes. A cancelled copy or shallow
copy of the output leaves the storage to the garbage collector. Direct
writes keep the caller's storage out of the cache.

On Linux, the adapter enables `TCP_NODELAY` after negotiating HTTP/2
over TCP. This reduces delays between small writes on different streams
and can increase the number of TCP segments. HTTP/1.1 keeps the original
socket setting. See the [local measurements](docs/local-validation.md#linux-small-write-latency)
for the latency and traffic tradeoff.

`Kemal.stop` stops accepting connections, interrupts pending TLS handshakes,
closes idle HTTP/1.1 keep-alive sockets and sends GOAWAY on HTTP/2.
Active HTTP/1.1 responses, upgrades and accepted HTTP/2 streams share
the listener's drain period of up to `Kemal.config.shutdown_timeout`.
When the deadline expires, the listener closes the remaining transports
and allows up to one second for cleanup. A reset or disconnect releases
pending stream I/O. Application work outside that I/O needs its own
cancellation or deadline. Kemal can also wait separately for handlers
still running when the listener returns.

When the client initiates GOAWAY, the adapter permits up to 100 ms to
receive trailing TLS records after HTTP/2 processing finishes. This avoids
resetting the TCP connection while the peer still has data in flight.
Server shutdown interrupts this wait.

## Server statistics

Call `server.stats` on the server returned by `Kemal::HTTP2.enable` to read
all four gauges and the following cumulative counters under one lock.
Counters start at zero for each listener. No metrics endpoint is installed.

| Counter | What it counts |
| --- | --- |
| `completed_requests` | Admitted HTTP/1.1 and HTTP/2 handlers that finished, including errors and cancellations. Upgrades count when the connection closes. |
| `rejected_connections` | Connections denied at listener admission. |
| `rejected_http1_requests` | HTTP/1.1 requests rejected with 503 at handler admission. |
| `refused_streams` | HTTP/2 REFUSED_STREAM resets submitted by the adapter. |
| `handshake_failures` | Failed TLS handshakes, including timeouts, excluding failures during shutdown. |
| `idle_timeouts`, `stream_timeouts` | HTTP/2 sessions drained for inactivity and streams cancelled for lack of progress, respectively. |
| `header_timeouts` | Connections closed for exceeding `headers_timeout`. |
| `fault_limits` | HTTP/2 connections closed after provoking too many stream resets. |
| `stream_closures` | Tracked HTTP/2 streams grouped by their final close reason. |

The closure histogram is a copy. Keys are `:no_error`, `:refused`,
`:cancelled`, `:protocol_error`, `:flow_control_error`, `:internal_error`,
`:other` and `:disconnected` (still open at session teardown). Unseen
reasons read as zero. A timed-out stream can also count as cancelled.
Neither handler completion nor a normal stream close confirms delivery to
the client. HTTP/1.1 socket timeouts have no separate counter.

## Design and scope

- libnghttp2 handles HPACK, protocol state and flow control. The adapter
  tracks frame boundaries in decrypted TLS chunks and checks stream IDs,
  PRIORITY and WINDOW_UPDATE before passing frames to libnghttp2. A
  fragmented header or short control frame needs at most 14 bytes of
  scratch space per connection. DATA payloads pass through directly.
  This avoids a dependency on a separate Crystal HTTP/2 shard. Include the
  native library in the application's normal system package updates.
- A single fiber owns OpenSSL and libnghttp2 for each HTTP/2 connection.
  A reader passes encrypted chunks through a bounded queue. The session
  returns stream window credit as the application reads. A response writer
  waits for its current buffer to be consumed before reusing it.
- On HTTP/2, an explicit `env.response.flush` can send headers and cookies
  before the first body bytes. Set the status and headers before flushing.
  `env.response.reset` clears an unsent draft, including after Early Hints.
  On HEAD it restarts the byte count for the replacement body.
  It raises `IO::Error` once the final headers have been sent.
  HEAD, 204, 205 and 304 responses finish with headers alone.
  After flushing a header-only response, the handler can still read an
  ongoing upload until it closes the response or returns.
- HTTP/2 sends a single `Content-Length` when repeated values agree.
  An invalid or conflicting length, or a body size mismatch detected
  before headers are sent, produces an empty 500 response. A length
  mismatch detected during streaming resets the affected stream.
- With Kemal's `gzip true`, HTTP/2 negotiates gzip, deflate or identity
  using Kemal's quality values and preserves existing `Vary` fields.
  Dynamic compression skips pre-encoded bodies, 206 responses, bodies
  with a digest field and fixed-length responses with `Accept-Ranges`.
  This lets `send_file` use the stored size for HEAD. Dynamic gzip output
  uses a zero timestamp to keep the bytes stable across requests.
  If middleware edits the headers after the first write, the adapter
  restores the selected coding and updates `Vary` and the final `ETag`
  before sending the buffered response. Dynamic compression drops a
  reintroduced source length. Buffered output and HEAD use the encoded
  byte count, and streaming output omits the length.
  A flush before the first body byte selects identity for both GET and
  HEAD. HTTP/1.1 keeps Crystal's compression middleware.
- On HTTP/2, `discard_unsent_body` clears the buffered body, any pending
  dynamic compression and the previous `ETag`, `Last-Modified`,
  `Content-Digest`, `Repr-Digest`, `Digest` and `Content-MD5` fields.
  It also clears `Content-Location`, `Content-Disposition` and
  `Accept-Ranges`. Set metadata for the replacement after the discard succeeds.
- When middleware wraps `env.response.output` with a forwarding IO such as
  `IO::MultiWriter`, closing the HTTP/2 response also finishes the underlying
  output. Discarding a draft resets the adapter's buffers and HEAD count
  and removes the old content coding when the IO forwards bytes directly.
  Middleware owns any copies or buffered bytes it keeps in its own IO.
- The adapter trims leading and trailing spaces and horizontal tabs from
  each outgoing field value. It preserves internal whitespace and repeated
  fields. See [RFC 9113 §8.2.1](https://www.rfc-editor.org/rfc/rfc9113.html#section-8.2.1).
- Request fields with an underscore in the name are dropped on HTTP/2.
  `HTTP::Headers` treats `_` and `-` as the same character, so `x_real_ip`
  could otherwise pass for the `X-Real-IP` of a proxy. HTTP/1.1 requests keep
  Crystal's behavior. Configure the proxy to drop such fields there.
- When both `Host` and `:authority` are present, the adapter compares host
  names and ports before dispatch. It accounts for hostname case, IPv6
  spelling and the request scheme's default port. Different targets cause
  a stream-local `PROTOCOL_ERROR`. Kemal sees the original `:authority`
  as `Host`. Schemes other than `http` and `https` and authorities that
  contain userinfo fail the same way. libnghttp2 1.68 ends the connection
  itself for userinfo and other malformed fields.
  See [RFC 9113 §8.3.1](https://www.rfc-editor.org/rfc/rfc9113.html#section-8.3.1).
- For requests with an open body and `Expect: 100-continue`, the session
  sends an interim 100 response after admission and request validation,
  before the handler reads the upload.
  Repeated `100-continue` expectations yield a single 100 response.
  Unsupported expectations receive a final 417 response.
- Final HTTP/2 responses include a `Date` field even when the response
  bypasses Kemal's middleware. An existing date is preserved.
- An unhandled application I/O error before final headers returns a
  generic 500 on an open HTTP/2 stream. After final headers, the adapter
  resets the affected stream.
- The dedicated context excludes SSLv3, TLS 1.0 and TLS 1.1 for both
  protocols. It disables compression and requests the OpenSSL
  no-renegotiation option where supported. Stricter version settings are
  preserved. Use a maintained userspace OpenSSL build that supports
  disabling renegotiation. Check the certificate, allowed cipher suites
  and any alternate SNI contexts against
  [RFC 9113 §9.2](https://www.rfc-editor.org/rfc/rfc9113.html#section-9.2).
  The adapter leaves the application's cipher list unchanged. The
  adapter depends on Crystal's socket BIO, request processor, `IO::MultiWriter`,
  header storage and response initialization. Recheck both protocols when
  changing the compiler or TLS stack. See the [stream and GET measurements](docs/local-validation.md#stream-size-and-get-response-allocations)
  for the allocation impact of the HTTP/2 response changes.
- HTTP/2 support excludes h2c, CONNECT tunnels, WebSockets over HTTP/2,
  server push and application access to trailers. Use one writer per
  response. Keep protocol upgrades on HTTP/1.1.

## Check locally

```sh
script/check
VARIANTS=1 RELEASE=1 script/check
GO_INTEROP=1 script/check
script/check-kemal
CRYSTAL=/path/to/crystal-1.12.0 FORMAT=0 script/check
H2SPEC=/path/to/h2spec RELEASE=1 script/check
```

For focused work, use the filenames in [spec/integration](spec/integration)
without their extensions. Run `shards install` first in a fresh worktree.

```sh
crystal spec spec/input_spec.cr spec/stream_spec.cr
H2_SCENARIO=admission crystal spec spec/server_spec.cr
script/check-scenarios uploads responses shutdown
```

`script/check-scenarios` compiles the selected Crystal fixtures and their
shared routes once, then runs the named scenarios in parallel. An unfinished
fixture outside the selection can stay in your checkout. Each scenario
gets a separate process, certificate and port.
Logs appear in argument order. The build uses a temporary cache unless
you set `CRYSTAL_CACHE_DIR`. Give concurrent builds separate cache paths.

`script/check` always clears the scenario filter. Its full run exercises
the shared listener with a fresh HTTP/2 session per scenario and runs
shutdown last.

The default command checks dependencies, formatting, the example and
integration specs. Crystal 1.21+ also runs with four workers and Kemal's
compression middleware enabled. Use the current
compiler for formatting. The test server uses a temporary certificate and
an ephemeral loopback port. Node clients verify ALPN, route and error
handling, forms, JSON, file ranges, content coding, multipart uploads,
filter responses, temporary file cleanup, stream cancellation, SSE,
deadlines and shutdown. `VARIANTS=1` adds separate
`-Dwithout_mt` and `-Dwithout_zlib` builds.

Use `script/check-kemal` after installing shards to run the installed
Kemal suite from a temporary copy. This checks the default behavior with
the adapter loaded and HTTP/2 disabled. Load `spec` before `http2`
in test suites using Kemal 1.15.0's `before_all` or `after_all` hooks.
Set `KEMAL_SPEC_WORKERS=4` on Crystal 1.21+ to exercise multiple workers.

On minimal Ubuntu images, install `media-types` if `/etc/mime.types` is
missing before running `script/check-kemal`. Crystal's built-in mappings
add `charset=utf-8` to HTML and plain text. Two Kemal 1.15.0 static file
specs expect the exact media types from the system file.

Set `H2SPEC` to an absolute path to
[h2spec v2.6.0](https://github.com/summerwind/h2spec/releases/tag/v2.6.0)
to run the full strict suite over TLS. This starts a temporary loopback
app that reads request bodies before responding so the client can finish
sending trailers. The checker rejects skips, missing cases and failures.
The JUnit report is saved in the per-compiler cache under
`.crystal/cache/http2-<version>/h2spec.xml` by default.

`GO_INTEROP=1` uses an optional local Go 1.21+ toolchain. The standard
`net/http` client checks TLS 1.2 and TLS 1.3 independently, with a verified
certificate. The TLS 1.2 run requires ECDHE-RSA-AES128-GCM-SHA256 with P-256.
It checks connection reuse, fixed-length bodies, 100 Continue,
uploads ending in trailers, repeated 103 Early Hints, field whitespace and
the 500 fallback for invalid final statuses. The adapter accepts trailers
without exposing them to the application.

GitHub Actions is manual only. A dispatch runs one selected compiler.
Pushes, pull requests and schedules do not start jobs.

## Local benchmarks

See [local validation results](docs/local-validation.md) for the tested
configurations, workload and observed measurements. The
[small server measurements](docs/small-server.md) cover CPU quotas,
handler concurrency and memory for long-lived requests.

The loopback fixture in `bench/server.cr` allows 1,024 connections and
1,024 handlers to accommodate high-concurrency trials. To compare
connection reuse with a 2 ms route delay, run the local benchmark.

```sh
WORKERS=4 REQUESTS=25000 CONCURRENCY=32 RELEASE=1 \
  script/local-server bench/server.cr node bench/client.mjs
```

The benchmark checks every status and response body, then reports throughput
and latency for an HTTP/1.1 keep-alive pool and one HTTP/2 session.

To measure multiple HTTP/2 sessions at fixed concurrency, run several trials.
The client reports one JSON object per trial and protocol. Each trial warms
the connections, checks every response and reports latency in milliseconds.

```sh
WORKERS=2 REQUESTS=51200 CONCURRENCY=128 H2_SESSIONS=8 TRIALS=3 \
  H2_ONLY=1 DELAY_MS=2 RELEASE=1 \
  script/local-server bench/server.cr node bench/client.mjs
```

Set `RESOURCES=1` to sample server CPU time and cumulative GC allocation
before and after each timed trial. This mode raises the benchmark server's
connection and handler limits by one for the HTTP/1.1 metrics connection.
The per-request deltas include the cost
of the benchmark control requests and other process activity. Use long
trials to amortize that cost. Allocation measures churn. See the
[buffer and response comparison](docs/local-validation.md#reusing-socket-buffers-and-sending-buffered-responses)
for latency, CPU time, allocation and resident memory measurements.

Each worker on the client issues its next request after the previous one
finishes. `CONCURRENCY` is the total across sessions. Each session carries
at most 100 simultaneous requests. The route echoes an ID after a simulated
wait of `DELAY_MS` milliseconds. Set it to zero to skip the wait. These
results include the client and TLS transport. Real routes also depend on
response size, middleware, CPU work and downstream latency.

For HTTP/2 GETs, `bench/parallel.mjs` drives each TLS session from a
separate Node worker thread. Use this when a single client event loop
limits throughput. Choose 1–16 sessions. Both `REQUESTS` and `CONCURRENCY`
must divide evenly across them. `WORKERS` controls the Crystal server.
All clients warm up before each trial and check every status and body.
The client always samples server CPU and allocations. Throughput includes
the time from releasing the first worker to completion of the last one.

```sh
WORKERS=4 H2_SESSIONS=4 CONCURRENCY=128 REQUESTS=120000 TRIALS=3 \
  DELAY_MS=0 RESOURCES=1 RELEASE=1 \
  script/local-server bench/server.cr node bench/parallel.mjs
```

See the [handler scheduling measurements](docs/local-validation.md#handler-scheduling-under-get-load)
for results with both clients.

Set `ECHO_BYTES=16384` to replace the delayed GET with a binary POST to
`/copy`. The client checks every echoed byte. This measures streaming in
both directions without an artificial delay.

Set `UPLOAD_BYTES=1048576` to send a binary POST to `/upload`. The
server reads the body in chunks of up to 16 KiB and the client checks
the returned byte count. Use only one of `UPLOAD_BYTES`, `ECHO_BYTES`
and `RESPONSE_BYTES` per run.

To measure the response path alone, set `RESPONSE_BYTES=16384`.
The server prepares a fixed binary payload
once and serves it on `GET /download` without a delay. The client
checks every response against that payload.

To measure wire size with repeated headers, use the local counting relay.
Each protocol uses one warmed connection for 250 identical exchanges.
Counts include TLS records and HTTP framing in both directions. They omit
the handshake and TCP/IP overhead. This measures the combined effect of
protocol differences, including HPACK.

```sh
script/local-server bench/server.cr node bench/headers.mjs
```

For a sustained run, set the duration in seconds. The client keeps
`H2_SESSIONS` sessions open (default two) while rotating one additional
connection. It compares every response including
binary uploads and samples the server's resident memory and descriptors
every ten seconds. Linux uses procfs. macOS requires `ps` and `lsof`.
The final socket and file descriptor counts must return to the warmed
baseline. macOS reports worker semaphores separately, since they can
be initialized lazily. Inspect the RSS trend for the chosen workload.

```sh
WORKERS=4 H2_SESSIONS=8 DURATION=300 RELEASE=1 \
  script/local-server bench/server.cr node bench/soak.mjs
```

For an extended run, capture the raw log and generate a report only
after the server has shut down successfully. The optional
`SOAK_RSS_LIMIT_MIB` stops the test if a sample exceeds the chosen server
RSS threshold. It defaults to zero (disabled) and applies only to the
benchmark. The report compares the first and last 30 running samples
(five minutes each), using shorter disjoint windows for short runs.

```sh
mkdir -p .crystal
WORKERS=4 H2_SESSIONS=2 DURATION=43200 RELEASE=1 SOAK_RSS_LIMIT_MIB=512 \
  script/local-server bench/server.cr node bench/soak.mjs > .crystal/soak.jsonl &&
  node bench/soak-report.mjs < .crystal/soak.jsonl
```

The soak server leaves GC to the runtime. Each persistent session sends
eight streams at a time and pauses 10 ms between batches. The rotating
client reconnects 100 ms after completing one batch. Each `interval`
reports counts and approximate p50, p95 and p99 in milliseconds since
the previous sample. The final `total` covers the entire run after warmup.
Separate histograms measure connection setup through TLS and the time
from opening a GET or upload stream through reading the full response.
The reporter checks interval counts against the totals and validates
the order of the latency percentiles in each histogram.
The GET includes the simulated delay (2 ms by default). Uploads echo
131,073 bytes. The client waits for responses before sending more work,
so request rate can drop when latency rises.

To measure quiet connections, allow at least 1,024 open files per process.
The first command keeps 1,000 TLS sessions open across GETs, 32 KiB uploads
and another GET. Compare the `get` and `upload` snapshots with their
respective `-quiet` snapshots 40 seconds later. The client requests GC
before each quiet interval and after the final GET. Compare deltas in
`allocatedKiB`, `cpuSeconds` and `collections` within each interval.

```sh
FORCE_GC=0 RELEASE=1 script/local-server bench/mixed.cr node bench/quiet.mjs

WORKERS=4 FORCE_GC=0 RELEASE=1 QUIET_SECONDS=15 RECOVERY_ROUNDS=20 \
  script/local-server bench/mixed.cr node bench/quiet.mjs
```

The second command starts with one upload per connection and sends a GET
on each connection every 15 seconds for 20 rounds with automatic GC.
After collecting at `resumed`, it repeats the upload and collects again
at `regrown`. Both modes verify payloads and check that streams, sessions,
handlers and descriptors drain. Use `H2_SESSIONS` to reduce the count and
`QUIET_SECONDS` to set the pause from 1 to 50 seconds. See the
[quiet connection results](docs/local-validation.md#quiet-http2-connections).

For the mixed workload, allow at least 1,024 open files per process
and enough free loopback ports for 1,000 concurrent TLS connections.
The test opens sessions in batches of 20, checks each session with SSE,
an unfinished POST and a GET, and pauses an 8 MiB file at 100, 500 and
1,000 sessions. A sibling request must complete before the client resumes
the download and verifies its SHA-256. A separate HTTP/1.1 control request
reports server counters and forces collection by default. Every round must return
to zero sessions and handlers and the initial descriptor count excluding
worker semaphores. Rounds are six seconds apart to allow port reuse.

```sh
WORKERS=4 ROUNDS=3 RELEASE=1 \
  script/local-server bench/mixed.cr node bench/mixed.mjs
```

For a longer memory profile, save the JSON lines and compare samples at
the same connection count. `SETTLE_SECONDS` adds a quiet period after the
last drain. The client samples RSS and descriptors every ten seconds
without sending requests, then takes a `settled` snapshot. Set `FORCE_GC=0`
to skip explicit collection throughout the workload and quiet period.
This leaves automatic GC enabled. In this mode the heap estimate can
include unreachable objects awaiting collection. Check `forcedGC` in
the summary before comparing runs.

To measure the effect of collection in the same process, set
`FORCE_GC=0 FINAL_GC=1`. The client records an extra `collected` sample
after the last drain or, with `SETTLE_SECONDS`, after the `settled` sample.
Only the extra sample requests a collection. It stays out of the round
medians and allocation rate. Compare `heapUsedKiB` and `rssKiB` separately.
The allocator may keep freed pages resident for reuse. See the
[Linux measurements](docs/local-validation.md#memory-after-drain).

```sh
mkdir -p .crystal
WORKERS=4 ROUNDS=40 SETTLE_SECONDS=60 RELEASE=1 \
  script/local-server bench/mixed.cr node bench/mixed.mjs > .crystal/mixed.jsonl &&
  node bench/memory.mjs < .crystal/mixed.jsonl
```

The summary compares medians of the first and last five rounds and
reports the largest sampled RSS at each load. Shorter runs use up to
half the rounds per window, with at least one sample. `heapUsedKiB` is
an estimate from heap size minus free bytes. `allocatedKiB` in the raw
log is cumulative allocation since startup. It can grow even if memory
is reused. The drain summary reports the change in that counter from
baseline through the last drain divided by the number of rounds as
`meanAllocatedPerRoundKiB`. Each drain checks that all 3,007 streams per
round closed. The reporter checks sample order and resource counts before
printing a summary, including rounds outside the median windows.

To check how long closed sessions remain reachable, run a separate
profile with `TRACK_SESSIONS=1`. The fixture keeps weak references to
the first 1,000 simultaneous HTTP/2 sessions. In the raw log,
`firstBatchAlive` is null before that sample and counts references still
present at each subsequent snapshot. The reporter checks that the count
never rises. Its `drained` summary includes `firstBatch` with the counts
at the first and last drains. `firstZeroDrain` is the first round with
no live references at drain, or null if any remain at the last drain.
These objects can outlive their sockets. GC timing varies, so this
diagnostic has no pass threshold.

```sh
mkdir -p .crystal
WORKERS=4 ROUNDS=4 SETTLE_SECONDS=10 TRACK_SESSIONS=1 RELEASE=1 \
  script/local-server bench/mixed.cr node bench/mixed.mjs > .crystal/tracked.jsonl &&
  node bench/memory.mjs < .crystal/tracked.jsonl
```

The control routes belong only to the disposable benchmark server.
Run these workloads separately on a development machine. They are
excluded from the manual CI job. The local runner treats Crystal runtime
`BUG:` diagnostics as failures. If its disposable server does not stop
within ten seconds after SIGTERM, the runner kills it and fails the run.

Loopback results depend on the workload and machine. Before deployment, test the
intended client mix, TLS configuration, sustained load and shutdown budget
on the target platform. The h2spec suite covers HTTP/2 and HPACK as
specified in RFCs 7540 and 7541. A passing run is not an exhaustive
assessment of [RFC 9113](https://www.rfc-editor.org/rfc/rfc9113.html).

## License

[MIT](LICENSE)
