# 0.1.0-beta.1

This beta adds HTTP/2 over TLS with HTTP/1.1 fallback to
Kemal 1.15.x. It requires libnghttp2 and a compatible OpenSSL runtime.
Use a dedicated TLS context and call `Kemal::HTTP2.enable(tls)` after
registering routes and middleware. Applications that pre-bind a listener
should call `bind_tls` on the returned server with the same context.
Let `Kemal.run` return after `Kemal.stop` so the listener can drain.

## Upgrading to 0.1.0-beta.1

From alpha.2 or alpha.3, set the `http2` version to `0.1.0-beta.1` in `shard.yml`,
run `shards update http2` and commit the updated `shard.lock`. The entry
point and minimum Crystal version are unchanged. Review the new per-client
limits and timeouts below before rolling out the beta.

For versions before alpha.2, the shard and entry point have also changed.

1. Replace the `kemal-http2` dependency with [the new `http2` entry](../README.md#add-to-a-kemal-app)
   using `github: kemalcr/http2` and `version: 0.1.0-beta.1`.
2. Change `require "kemal-http2"` to `require "http2"`.
3. Run `shards install`, check the source and version in `shard.lock`,
   and commit the updated lockfile in your application.

If your application already depends on `ysbaddaden/http2`, including
through another shard, Shards cannot resolve both sources under the same
name.

## Changes in 0.1.0-beta.1

### Listener limits and request handling

- An authority that cannot be parsed resets its own stream. Before, a port
  such as `99999999999` next to a different `Host` ended the connection and
  every other stream on it.
- `handshake_timeout` now covers the whole TLS negotiation. The new
  `headers_timeout` option (30 seconds) bounds a request head. A peer can no
  longer hold a connection by sending one byte at a time.
- With the default settings, one client address can hold 192 of 256
  connections and 100 of 128 handlers. If all requests come from a single
  proxy, configure per-client limits there and pass `nil` for both
  `max_client_connections` and `max_client_handlers` on the listener.
  See [operating the server](../README.md#operating-the-server) for details.
- `idle_timeout` ignores PING and other control frames. Clients that relied
  on PING to keep an unused connection open receive a GOAWAY.
- A connection that provokes too many stream resets ends with
  `ENHANCE_YOUR_CALM` ([CVE-2025-8671](https://www.cve.org/CVERecord?id=CVE-2025-8671)).
- Request schemes other than `http` and `https` and authorities with
  userinfo receive a `PROTOCOL_ERROR`.
- HTTP/1.1 requests with an invalid method or `Content-Length` receive a
  400. Before, the parser error ended the connection without a response and
  printed a backtrace for each request.
- A response header block too large for libnghttp2 (64 KiB) becomes a 500.
  Before, the stream hung until `stream_timeout`. Oversized Early Hints are
  skipped.
- HTTP/2 request fields with an underscore in the name are dropped, as in
  nginx. Crystal treats `_` and `-` as the same character, so a client could
  forge a field such as `X-Forwarded-For` behind a proxy.
- Errors from streams cancelled by the client are logged without a backtrace.
- `server.stats` adds `header_timeouts` and `fault_limits`.

Slow request bodies and slow readers still count as progress, and several
addresses together can still fill the listener. Set application deadlines
and lower the per-client limits for public services.

### Streaming and response handling

- The adapter reuses socket read buffers for TLS plaintext and grows
  small response buffers on demand. See the [buffer measurements](local-validation.md#smaller-http2-buffers).
- Closing an upload releases unread data. Cancelling a stream wakes
  blocked writers and readers.
- HTTP/2 compression accounts for byte ranges, content digests and
  updated response headers. Replacing a buffered response clears stale
  download metadata.
- HTTP/1.1 responses signal `Connection: close` when request body bytes
  remain unread and the response headers can still be changed.

## Changes in 0.1.0-alpha.3

- Error pages no longer inherit `Content-Range` from a discarded 416
  response. A 416 response still reports the resource size.
- A flushed response can finish without waiting for more flow control
  credit when there are no bytes left to send.
- Flushing a header-only response leaves the upload readable until the
  handler closes the response or returns.
- Contributors can [run selected TLS scenarios](../README.md#check-locally)
  in parallel with a separate listener for each scenario.

## Changes in 0.1.0-alpha.1

- A normal stream close preserves unread upload bytes and EOF. Cancelling
  a stream still wakes blocked readers and releases their buffers.
- TLS negotiation and HTTP/2 writes respect shorter socket timeouts.
- Response length checks use the headers sent to the client. An error page
  that replaces a buffered HTTP/2 download drops its old length, coding,
  attachment name and partial range.
- When Kemal's compression middleware handles an exception before the first
  flush, the adapter restores the original output for the error page.
  HTTP/1.1 fallback still uses the installed Kemal version's error handling.
- The soak report checks sample ordering and cumulative counts.

## Integration checks

An existing Kemal app with its own CLI, middleware and listener binding
was built in release mode with the local shard and Crystal 1.22.3.
All 204 application specs passed. A separate loopback run covered the
following cases.

- Plain HTTP/1.1 and TLS negotiation for HTTP/1.1 and HTTP/2.
- Identical response bytes across TLS protocols for HTML, CSS and JSON.
- Gzip decoding, conditional GET with ETag, HEAD and a 404 response.
- 32 concurrent health checks on one HTTP/2 connection and clean shutdown.

## Before production use

Review the [listener limits](../README.md#operating-the-server) and
[validation results](local-validation.md) before deploying. Check memory
and tail latency in a sustained run and repeat the suite on native
Linux amd64. The previous amd64 VM ran under Rosetta. The macOS memory
increase in an experimental TCP configuration remains unexplained.
The adapter enables TCP_NODELAY only on Linux.

The beta excludes h2c, HTTP/2 WebSockets, CONNECT tunnels, server push
and application access to trailers. No change to the Kemal repository
is required. To revert, restore the app's original listener binding,
remove the adapter dependency and rebuild with the original lockfile.
