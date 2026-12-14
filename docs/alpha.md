# 0.1.0-alpha.2

This experimental adapter adds HTTP/2 over TLS with HTTP/1.1 fallback to
Kemal 1.15.x. It requires libnghttp2 and a compatible OpenSSL runtime.
Use a dedicated TLS context and call `Kemal::HTTP2.enable(tls)` after
registering routes and middleware. Applications that pre-bind a listener
should call `bind_tls` on the returned server with the same context.
Let `Kemal.run` return after `Kemal.stop` so the listener can drain.

## Upgrading to 0.1.0-alpha.2

The shard and its entry point are now named `http2`. The namespace and
listener API remain `Kemal::HTTP2`.

1. Replace the `kemal-http2` dependency with [the new `http2` entry](../README.md#add-to-a-kemal-app)
   using `github: kemalcr/http2` and `version: 0.1.0-alpha.2`.
2. Change `require "kemal-http2"` to `require "http2"`.
3. Run `shards install`, check the source and version in `shard.lock`,
   and commit the updated lockfile in your application.

The earlier tags still declare `kemal-http2`. If your application already
depends on `ysbaddaden/http2`, including through another shard, Shards
cannot resolve both sources under the same name.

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

The alpha excludes h2c, HTTP/2 WebSockets, CONNECT tunnels, server push
and application access to trailers. No change to the Kemal repository
is required. To revert, restore the app's original listener binding,
remove the adapter dependency and rebuild with the original lockfile.
